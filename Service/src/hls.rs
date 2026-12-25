use std::{
    collections::HashMap,
    ffi::OsString,
    fmt::Write as _,
    fs::{self, File},
    path::{Path, PathBuf},
    process::Command,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::UNIX_EPOCH,
};

use anyhow::{Context, Result, bail};
use sha2::{Digest, Sha256};
use tokio::{
    sync::{Mutex, RwLock, mpsc, mpsc::error::TrySendError, watch},
    task::JoinHandle,
};
use tracing::{debug, error, info, warn};

use crate::asset_layout::{
    ensure_contained, grouped_video_dir, validate_category, validate_component,
};
use crate::discovery::{
    PUBLISHED_ASSET_FILE, PUBLISHED_ASSET_SCHEMA_VERSION, PublishedAssetManifest, VideoEntry,
};

const PROFILE_VERSION: &str = "hls-cmaf-720p-v1";
const PLAYLIST_FILE: &str = "index.m3u8";
const INIT_FILE: &str = "init.mp4";

/// 单个视频的 HLS 生成状态。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum HlsStatus {
    Pending,
    Processing,
    Ready,
    Failed,
}

impl HlsStatus {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Pending => "pending",
            Self::Processing => "processing",
            Self::Ready => "ready",
            Self::Failed => "failed",
        }
    }
}

/// API 查询所需的只读 HLS 状态快照。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct HlsSnapshot {
    pub status: HlsStatus,
    pub version: Option<String>,
}

#[derive(Clone, Debug, Eq, PartialEq)]
struct HlsState {
    version: String,
    status: HlsStatus,
    asset_dir: PathBuf,
}

#[derive(Clone, Debug)]
struct HlsJob {
    entry: Arc<VideoEntry>,
    version: String,
    asset_dir: PathBuf,
}

/// HLS/CMAF 转码器，测试中可替换为轻量实现。
pub trait HlsGenerator: Send + Sync {
    fn generate(&self, video_path: &Path, output_dir: &Path) -> Result<()>;
}

/// 使用 FFmpeg 生成单路 720p HLS VOD 与 CMAF/fMP4 分片。
#[derive(Clone, Debug)]
pub struct FfmpegHlsGenerator {
    executable: OsString,
}

impl FfmpegHlsGenerator {
    pub fn new(executable: OsString) -> Self {
        Self { executable }
    }
}

impl HlsGenerator for FfmpegHlsGenerator {
    fn generate(&self, video_path: &Path, output_dir: &Path) -> Result<()> {
        fs::create_dir_all(output_dir)
            .with_context(|| format!("无法创建 HLS 临时目录：{}", output_dir.display()))?;

        let output = Command::new(&self.executable)
            .current_dir(output_dir)
            .args([
                "-hide_banner",
                "-loglevel",
                "error",
                "-nostdin",
                "-y",
                "-i",
            ])
            .arg(video_path)
            .args([
                "-map",
                "0:v:0",
                "-map",
                "0:a:0?",
                "-sn",
                "-dn",
                "-vf",
                "scale='min(1280,iw)':'min(720,ih)':force_original_aspect_ratio=decrease:force_divisible_by=2",
                "-c:v",
                "libx264",
                "-preset",
                "veryfast",
                "-pix_fmt",
                "yuv420p",
                "-b:v",
                "1200k",
                "-maxrate",
                "1400k",
                "-bufsize",
                "2800k",
                "-force_key_frames",
                "expr:gte(t,n_forced*6)",
                "-threads",
                "2",
                "-c:a",
                "aac",
                "-b:a",
                "96k",
                "-f",
                "hls",
                "-hls_time",
                "6",
                "-hls_list_size",
                "0",
                "-hls_playlist_type",
                "vod",
                "-hls_segment_type",
                "fmp4",
                "-hls_fmp4_init_filename",
                INIT_FILE,
                "-hls_flags",
                "independent_segments+temp_file",
                "-hls_segment_filename",
                "seg_%05d.m4s",
                PLAYLIST_FILE,
            ])
            .output()
            .with_context(|| format!("无法启动 FFmpeg：{}", self.executable.to_string_lossy()))?;

        if !output.status.success() {
            bail!(
                "FFmpeg 生成 HLS 失败（{}）：{}",
                output.status,
                concise_stderr(&output.stderr)
            );
        }
        validate_output(output_dir)
    }
}

/// 管理 HLS 预热队列、版本化缓存和对外可见状态。
#[derive(Clone)]
pub struct HlsManager {
    cache_dir: PathBuf,
    prewarm_limit: usize,
    states: Arc<RwLock<HashMap<String, HlsState>>>,
    sync_lock: Arc<Mutex<()>>,
    applied_catalog_generation: Arc<AtomicU64>,
    sender: mpsc::Sender<HlsJob>,
}

impl HlsManager {
    pub fn start(
        cache_dir: PathBuf,
        ffmpeg_bin: OsString,
        prewarm_limit: usize,
        stop_rx: watch::Receiver<bool>,
    ) -> Result<(Self, JoinHandle<()>)> {
        Self::start_with_generator(
            cache_dir,
            prewarm_limit,
            Arc::new(FfmpegHlsGenerator::new(ffmpeg_bin)),
            stop_rx,
        )
    }

    fn start_with_generator(
        cache_dir: PathBuf,
        prewarm_limit: usize,
        generator: Arc<dyn HlsGenerator>,
        stop_rx: watch::Receiver<bool>,
    ) -> Result<(Self, JoinHandle<()>)> {
        fs::create_dir_all(&cache_dir)
            .with_context(|| format!("无法创建 HLS 缓存目录：{}", cache_dir.display()))?;
        let cache_dir = cache_dir
            .canonicalize()
            .context("无法规范化 HLS 资产目录")?;
        let (sender, receiver) = mpsc::channel(64);
        let states = Arc::new(RwLock::new(HashMap::new()));
        let manager = Self {
            cache_dir: cache_dir.clone(),
            prewarm_limit,
            states: Arc::clone(&states),
            sync_lock: Arc::default(),
            applied_catalog_generation: Arc::default(),
            sender,
        };
        let handle = tokio::spawn(run_worker(cache_dir, states, generator, receiver, stop_rx));
        Ok((manager, handle))
    }

    /// 启动服务时先恢复已发布资产，避免正式资产短暂回退到待处理状态。
    pub async fn restore_published_entries(&self, entries: &[Arc<VideoEntry>]) {
        let _guard = self.sync_lock.lock().await;
        self.sync_published_entries(entries, true).await;
    }

    async fn sync_published_entries(&self, entries: &[Arc<VideoEntry>], restore: bool) -> bool {
        let mut batch = Vec::new();
        {
            let states = self.states.read().await;
            for entry in entries {
                let (Some(version), Some(dir)) =
                    (&entry.published_hls_version, entry.cover_path.parent())
                else {
                    continue;
                };
                let previous = states.get(&entry.id);
                // 成功扫描已校验过本批资产，同版本、同目录的就绪项无需再次访问磁盘。
                if previous.is_some_and(|state| {
                    restore
                        || (state.status == HlsStatus::Ready
                            && state.version == *version
                            && state.asset_dir == dir)
                }) {
                    continue;
                }
                batch.push((
                    entry.id.clone(),
                    previous.cloned(),
                    HlsState {
                        version: version.clone(),
                        status: HlsStatus::Ready,
                        asset_dir: dir.to_owned(),
                    },
                ));
            }
        }
        if batch.is_empty() {
            return true;
        }
        let root = self.cache_dir.clone();
        let result = tokio::task::spawn_blocking(move || {
            for (_, _, state) in &mut batch {
                if ensure_contained(&root, &state.asset_dir)
                    .and_then(|_| validate_published_asset(&state.asset_dir))
                    .is_err()
                {
                    state.status = HlsStatus::Failed;
                }
            }
            batch
        })
        .await;
        let batch = match result {
            Ok(batch) => batch,
            Err(error) => {
                error!("已发布 HLS 资产校验任务异常退出：{error}");
                return false;
            }
        };
        let mut states = self.states.write().await;
        for (id, previous, state) in batch {
            // 转码任务不持有批次锁，仅替换校验前看到的状态。
            if states.get(&id) == previous.as_ref()
                && (!restore || state.status == HlsStatus::Ready)
            {
                states.insert(id, state);
            }
        }
        true
    }

    /// 只为收件箱中的源视频排队；已发布资产仅恢复状态，不会重复转码。
    pub async fn enqueue_entries(&self, entries: &[Arc<VideoEntry>]) {
        self.enqueue_batch(None, entries).await;
    }

    pub async fn enqueue_catalog_entries(&self, generation: u64, entries: &[Arc<VideoEntry>]) {
        self.enqueue_batch(Some(generation), entries).await;
    }

    async fn enqueue_batch(&self, generation: Option<u64>, entries: &[Arc<VideoEntry>]) {
        let _guard = self.sync_lock.lock().await;
        if generation.is_some_and(|g| g < self.applied_catalog_generation.load(Ordering::Acquire)) {
            return;
        }
        if self.sync_published_entries(entries, false).await
            && let Some(generation) = generation
        {
            self.applied_catalog_generation
                .store(generation, Ordering::Release);
        }
        drop(_guard);

        let mut incoming_count = 0usize;
        for entry in entries {
            if entry.published_hls_version.is_some() {
                continue;
            }

            let Some(video_path) = entry.video_path.as_ref() else {
                continue;
            };
            let version = match media_version(video_path) {
                Ok(version) => version,
                Err(error) => {
                    warn!(
                        "无法计算 HLS 缓存版本，已跳过 {}：{error:#}",
                        entry.relative_video_path
                    );
                    continue;
                }
            };
            let final_dir = match self.incoming_asset_dir(entry, &version) {
                Ok(path) => path,
                Err(error) => {
                    error!(
                        "视频分类路径无效，已跳过 {}：{error:#}",
                        entry.relative_video_path
                    );
                    continue;
                }
            };
            // 兼容尚未整理的旧分片；只接管现有完整产物，不自动移动正式资产，且不占用新增转码名额。
            let legacy_dir = self.cache_dir.join(&entry.id).join(&version);
            let existing_dir = if validate_output(&final_dir).is_ok() {
                Some(final_dir.clone())
            } else if ensure_contained(&self.cache_dir, &legacy_dir).is_ok()
                && validate_output(&legacy_dir).is_ok()
            {
                Some(legacy_dir)
            } else {
                None
            };
            if let Some(final_dir) = existing_dir {
                match finalize_existing_asset(&final_dir, entry, &version) {
                    Ok(()) => {
                        let should_cleanup = {
                            let mut states = self.states.write().await;
                            match states.get(&entry.id) {
                                Some(state) if state.version != version => false,
                                _ => {
                                    states.insert(
                                        entry.id.clone(),
                                        HlsState {
                                            version: version.clone(),
                                            status: HlsStatus::Ready,
                                            asset_dir: final_dir,
                                        },
                                    );
                                    true
                                }
                            }
                        };
                        if should_cleanup {
                            cleanup_incoming_source(entry, &version);
                        }
                    }
                    Err(error) => {
                        error!(
                            "无法接管已有 HLS 资产 {}：{error:#}",
                            entry.relative_video_path
                        );
                        self.states.write().await.insert(
                            entry.id.clone(),
                            HlsState {
                                version,
                                status: HlsStatus::Failed,
                                asset_dir: final_dir,
                            },
                        );
                    }
                }
                continue;
            }

            if self.prewarm_limit > 0 && incoming_count >= self.prewarm_limit {
                continue;
            }
            incoming_count += 1;
            let previous = {
                let states = self.states.read().await;
                let state = states.get(&entry.id);
                if state.is_some_and(|state| state.version == version) {
                    continue;
                }
                state.cloned()
            };

            let permit = match self.sender.try_reserve() {
                Ok(permit) => permit,
                Err(TrySendError::Full(_)) => {
                    debug!("HLS 转码队列已满，剩余源视频留待下次扫描");
                    break;
                }
                Err(TrySendError::Closed(_)) => {
                    error!(
                        "HLS 转码队列已停止，无法继续预热：{}",
                        entry.relative_video_path
                    );
                    break;
                }
            };
            if generation
                .is_some_and(|g| g < self.applied_catalog_generation.load(Ordering::Acquire))
            {
                break;
            }
            let mut states = self.states.write().await;
            // 允许同路径重新投放，但不覆盖快检后并发入队或发布的资产。
            if states.get(&entry.id) != previous.as_ref() {
                continue;
            }
            states.insert(
                entry.id.clone(),
                HlsState {
                    version: version.clone(),
                    status: HlsStatus::Processing,
                    asset_dir: final_dir.clone(),
                },
            );
            permit.send(HlsJob {
                entry: Arc::clone(entry),
                version,
                asset_dir: final_dir,
            });
        }
    }

    pub async fn snapshot(&self, id: &str) -> HlsSnapshot {
        match self.states.read().await.get(id) {
            Some(state) => HlsSnapshot {
                status: state.status,
                version: (state.status == HlsStatus::Ready).then(|| state.version.clone()),
            },
            None => HlsSnapshot {
                status: HlsStatus::Pending,
                version: None,
            },
        }
    }

    /// 仅允许读取当前已发布版本中的固定 HLS 文件名。
    pub async fn resolve_asset_path(&self, id: &str, version: &str, file: &str) -> Option<PathBuf> {
        if !is_allowed_asset_name(file) {
            return None;
        }
        let path = self.ready_asset_dir(id, Some(version)).await?.join(file);
        ensure_contained(&self.cache_dir, &path).ok()?;
        is_readable_nonempty_file(&path).then_some(path)
    }

    /// 源文件清理和目录快照切换期间，封面始终从正式资产兜底读取。
    pub async fn resolve_cover_path(&self, id: &str) -> Option<PathBuf> {
        let dir = self.ready_asset_dir(id, None).await?;
        let path = published_cover_path(&dir).ok()?;
        ensure_contained(&self.cache_dir, &path).ok()?;
        Some(path)
    }

    async fn ready_asset_dir(&self, id: &str, version: Option<&str>) -> Option<PathBuf> {
        let states = self.states.read().await;
        let state = states.get(id)?;
        (state.status == HlsStatus::Ready && version.is_none_or(|v| state.version == v))
            .then(|| state.asset_dir.clone())
    }

    fn incoming_asset_dir(&self, entry: &VideoEntry, version: &str) -> Result<PathBuf> {
        validate_category(&entry.folder_path, &entry.relative_video_path)?;
        validate_component(version)?;
        let path = grouped_video_dir(&self.cache_dir, &entry.folder_path, &entry.id)?.join(version);
        ensure_contained(&self.cache_dir, &path)?;
        Ok(path)
    }

    #[cfg(test)]
    pub async fn publish_test_asset(&self, id: &str, version: &str) -> Result<()> {
        let output_dir = self.cache_dir.join(id).join(version);
        fs::create_dir_all(&output_dir)?;
        fs::write(output_dir.join(PLAYLIST_FILE), "#EXTM3U\n#EXT-X-ENDLIST\n")?;
        fs::write(output_dir.join(INIT_FILE), b"init")?;
        fs::write(output_dir.join("seg_00000.m4s"), b"segment")?;
        self.states.write().await.insert(
            id.to_owned(),
            HlsState {
                version: version.to_owned(),
                status: HlsStatus::Ready,
                asset_dir: output_dir,
            },
        );
        Ok(())
    }
}

async fn run_worker(
    cache_dir: PathBuf,
    states: Arc<RwLock<HashMap<String, HlsState>>>,
    generator: Arc<dyn HlsGenerator>,
    mut receiver: mpsc::Receiver<HlsJob>,
    mut stop_rx: watch::Receiver<bool>,
) {
    loop {
        let job = tokio::select! {
            changed = stop_rx.changed() => {
                if changed.is_err() || *stop_rx.borrow() {
                    break;
                }
                continue;
            }
            job = receiver.recv() => job,
        };
        let Some(job) = job else {
            break;
        };

        info!("开始生成 HLS/CMAF：{}", job.entry.title);
        let job_for_worker = job.clone();
        let cache_for_worker = cache_dir.clone();
        let generator_for_worker = Arc::clone(&generator);
        let result = tokio::task::spawn_blocking(move || {
            generate_atomically(
                &cache_for_worker,
                &job_for_worker,
                generator_for_worker.as_ref(),
            )
        })
        .await;

        let succeeded = matches!(result, Ok(Ok(())));
        match result {
            Ok(Ok(())) => info!("HLS/CMAF 生成完成：{}", job.entry.title),
            Ok(Err(error)) => error!("HLS/CMAF 生成失败 {}：{error:#}", job.entry.title),
            Err(error) => error!("HLS/CMAF 转码任务异常结束 {}：{error}", job.entry.title),
        }

        let mut states = states.write().await;
        if let Some(state) = states.get_mut(&job.entry.id)
            && state.version == job.version
        {
            state.status = if succeeded {
                HlsStatus::Ready
            } else {
                HlsStatus::Failed
            };
        }
    }
    info!("HLS/CMAF 后台生成任务已停止");
}

fn generate_atomically(cache_dir: &Path, job: &HlsJob, generator: &dyn HlsGenerator) -> Result<()> {
    ensure_contained(cache_dir, &job.asset_dir)?;
    let parent_dir = job.asset_dir.parent().context("HLS 资产缺少视频目录")?;
    fs::create_dir_all(parent_dir)
        .with_context(|| format!("无法创建视频 HLS 缓存目录：{}", parent_dir.display()))?;
    let final_dir = &job.asset_dir;
    if validate_output(final_dir).is_ok() {
        finalize_existing_asset(final_dir, &job.entry, &job.version)?;
        cleanup_incoming_source(&job.entry, &job.version);
        return Ok(());
    }

    let temporary_dir = parent_dir.join(format!(".{}.tmp", job.version));
    ensure_contained(cache_dir, &temporary_dir)?;
    remove_dir_if_exists(&temporary_dir)?;
    fs::create_dir_all(&temporary_dir)
        .with_context(|| format!("无法创建 HLS 临时目录：{}", temporary_dir.display()))?;

    let video_path = job
        .entry
        .video_path
        .as_deref()
        .context("HLS 转码任务缺少源视频")?;
    if let Err(error) = generator.generate(video_path, &temporary_dir) {
        let _ = fs::remove_dir_all(&temporary_dir);
        return Err(error);
    }
    if matches!(media_version(video_path), Ok(ref current) if current != &job.version) {
        let _ = fs::remove_dir_all(&temporary_dir);
        warn!(
            "源视频在转码期间已被新版替换，放弃发布旧版本 {}：{}",
            job.version, job.entry.relative_video_path
        );
        return Ok(());
    }
    write_published_asset(&temporary_dir, &job.entry, &job.version)?;
    validate_output(&temporary_dir)?;
    validate_published_asset(&temporary_dir)?;
    remove_dir_if_exists(final_dir)?;
    fs::rename(&temporary_dir, final_dir).with_context(|| {
        format!(
            "无法原子发布 HLS 缓存：{} -> {}",
            temporary_dir.display(),
            final_dir.display()
        )
    })?;
    remove_stale_versions(parent_dir, &job.version);
    remove_superseded_legacy_asset(cache_dir, &job.entry);
    cleanup_incoming_source(&job.entry, &job.version);
    Ok(())
}

/// 重新投放同一路径并发布新版后，旧布局的旧版本也必须失效，防止下架分类后旧内容复现。
fn remove_superseded_legacy_asset(cache_dir: &Path, entry: &VideoEntry) {
    let legacy_dir = cache_dir.join(&entry.id);
    if !legacy_dir.exists() {
        return;
    }
    let result = (|| -> Result<()> {
        ensure_contained(cache_dir, &legacy_dir)?;
        for version in fs::read_dir(&legacy_dir)? {
            let version = version?;
            let old = crate::discovery::parse_published_asset(
                cache_dir,
                &version.path().join(PUBLISHED_ASSET_FILE),
            )?;
            if old.relative_video_path != entry.relative_video_path {
                bail!("旧版本不属于当前视频，拒绝清理");
            }
            // 清理前检查全部子项，不能把未知文件或链接当作旧版本递归删除。
            for child in walkdir::WalkDir::new(version.path()).follow_links(false) {
                ensure_contained(cache_dir, child?.path())?;
            }
        }
        fs::remove_dir_all(&legacy_dir).context("无法清理已被新版替代的旧布局版本")
    })();
    if let Err(error) = result {
        warn!(
            "新版已发布，但旧布局版本需人工核对 {}：{error:#}",
            legacy_dir.display()
        );
    }
}

fn finalize_existing_asset(output_dir: &Path, entry: &VideoEntry, version: &str) -> Result<()> {
    if validate_published_asset(output_dir).is_ok() {
        return Ok(());
    }
    write_published_asset(output_dir, entry, version)?;
    validate_published_asset(output_dir)
}

fn write_published_asset(output_dir: &Path, entry: &VideoEntry, version: &str) -> Result<()> {
    let cover_extension = entry
        .cover_path
        .extension()
        .map(|value| value.to_string_lossy().to_ascii_lowercase())
        .filter(|value| matches!(value.as_str(), "webp" | "png" | "jpg" | "jpeg"))
        .unwrap_or_else(|| "png".to_owned());
    let cover_file = format!("cover.{cover_extension}");
    let cover_path = output_dir.join(&cover_file);
    let temporary_cover = output_dir.join(format!(".{cover_file}.tmp"));
    fs::copy(&entry.cover_path, &temporary_cover).with_context(|| {
        format!(
            "无法复制正式资产封面：{} -> {}",
            entry.cover_path.display(),
            temporary_cover.display()
        )
    })?;
    if cover_path.exists() {
        fs::remove_file(&cover_path)
            .with_context(|| format!("无法替换正式资产封面：{}", cover_path.display()))?;
    }
    fs::rename(&temporary_cover, &cover_path).with_context(|| {
        format!(
            "无法发布正式资产封面：{} -> {}",
            temporary_cover.display(),
            cover_path.display()
        )
    })?;

    let manifest = PublishedAssetManifest {
        schema_version: PUBLISHED_ASSET_SCHEMA_VERSION,
        id: entry.id.clone(),
        version: version.to_owned(),
        title: entry.title.clone(),
        folder_path: entry.folder_path.clone(),
        relative_video_path: entry.relative_video_path.clone(),
        cover_file,
    };
    let bytes = serde_json::to_vec_pretty(&manifest).context("无法序列化正式资产元数据")?;
    let manifest_path = output_dir.join(PUBLISHED_ASSET_FILE);
    let temporary_manifest = output_dir.join(format!(".{PUBLISHED_ASSET_FILE}.tmp"));
    fs::write(&temporary_manifest, bytes).with_context(|| {
        format!(
            "无法写入正式资产临时元数据：{}",
            temporary_manifest.display()
        )
    })?;
    if manifest_path.exists() {
        fs::remove_file(&manifest_path)
            .with_context(|| format!("无法替换正式资产元数据：{}", manifest_path.display()))?;
    }
    fs::rename(&temporary_manifest, &manifest_path).with_context(|| {
        format!(
            "无法发布正式资产元数据：{} -> {}",
            temporary_manifest.display(),
            manifest_path.display()
        )
    })?;
    Ok(())
}

fn validate_published_asset(output_dir: &Path) -> Result<()> {
    validate_output(output_dir)?;
    published_cover_path(output_dir)?;
    Ok(())
}

fn published_cover_path(output_dir: &Path) -> Result<PathBuf> {
    let manifest_path = output_dir.join(PUBLISHED_ASSET_FILE);
    let bytes = fs::read(&manifest_path)
        .with_context(|| format!("无法读取正式资产元数据：{}", manifest_path.display()))?;
    let manifest: PublishedAssetManifest = serde_json::from_slice(&bytes)
        .with_context(|| format!("正式资产元数据格式无效：{}", manifest_path.display()))?;
    if manifest.schema_version != PUBLISHED_ASSET_SCHEMA_VERSION {
        bail!("不支持的正式资产元数据版本：{}", manifest.schema_version);
    }
    let cover_name = Path::new(&manifest.cover_file);
    let cover_path = output_dir.join(cover_name);
    if cover_name.components().count() != 1
        || cover_name.file_name().and_then(|value| value.to_str())
            != Some(manifest.cover_file.as_str())
        || !is_readable_nonempty_file(&cover_path)
    {
        bail!("正式资产封面不存在或文件名无效");
    }
    Ok(cover_path)
}

fn cleanup_incoming_source(entry: &VideoEntry, expected_version: &str) {
    let Some(video_path) = entry.video_path.as_ref() else {
        return;
    };
    match media_version(video_path) {
        Ok(current) if current == expected_version => {}
        Ok(_) => {
            warn!(
                "源文件版本已变化，保留新版源文件不清理：{}",
                video_path.display()
            );
            return;
        }
        Err(_) => return,
    }
    let mut paths = Vec::from([video_path.clone()]);
    if let (Some(parent), Some(stem)) = (video_path.parent(), video_path.file_stem())
        && let Ok(children) = fs::read_dir(parent)
    {
        for child in children.filter_map(Result::ok) {
            let path = child.path();
            if path == *video_path
                || child
                    .file_type()
                    .map(|kind| !kind.is_file())
                    .unwrap_or(true)
                || path.file_stem() != Some(stem)
            {
                continue;
            }
            let extension = path
                .extension()
                .map(|value| value.to_string_lossy().to_ascii_lowercase());
            if matches!(extension.as_deref(), Some("webp" | "png" | "jpg" | "jpeg")) {
                paths.push(path);
            }
        }
    }

    for path in paths {
        match fs::remove_file(&path) {
            Ok(()) => info!("正式资产已发布，已清理源文件：{}", path.display()),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => warn!(
                "正式资产已发布，但源文件清理失败 {}：{error}",
                path.display()
            ),
        }
    }
}

fn remove_stale_versions(parent_dir: &Path, active_version: &str) {
    let Ok(entries) = fs::read_dir(parent_dir) else {
        return;
    };
    for entry in entries.filter_map(Result::ok) {
        if entry.file_name() == active_version
            || !entry.file_type().is_ok_and(|kind| kind.is_dir())
            || ensure_contained(parent_dir, &entry.path()).is_err()
        {
            continue;
        }
        if let Err(error) = fs::remove_dir_all(entry.path()) {
            warn!("清理旧版 HLS 资产失败 {}：{error}", entry.path().display());
        }
    }
}

fn validate_output(output_dir: &Path) -> Result<()> {
    if !is_readable_nonempty_file(&output_dir.join(PLAYLIST_FILE)) {
        bail!("HLS 清单不存在或为空");
    }
    if !is_readable_nonempty_file(&output_dir.join(INIT_FILE)) {
        bail!("HLS 初始化分片不存在或为空");
    }
    let has_segment = fs::read_dir(output_dir)
        .with_context(|| format!("无法读取 HLS 输出目录：{}", output_dir.display()))?
        .filter_map(Result::ok)
        .any(|entry| {
            let name = entry.file_name();
            let name = name.to_string_lossy();
            is_media_segment_name(&name) && is_readable_nonempty_file(&entry.path())
        });
    if !has_segment {
        bail!("HLS 媒体分片不存在或为空");
    }
    Ok(())
}

fn media_version(video_path: &Path) -> Result<String> {
    let metadata = fs::metadata(video_path)
        .with_context(|| format!("无法读取视频元数据：{}", video_path.display()))?;
    let modified_nanos = metadata
        .modified()
        .ok()
        .and_then(|value| value.duration_since(UNIX_EPOCH).ok())
        .map(|value| value.as_nanos())
        .unwrap_or_default();
    let mut hasher = Sha256::new();
    hasher.update(PROFILE_VERSION.as_bytes());
    hasher.update(metadata.len().to_le_bytes());
    hasher.update(modified_nanos.to_le_bytes());
    let digest = hasher.finalize();
    let mut version = String::with_capacity(16);
    for byte in &digest[..8] {
        write!(&mut version, "{byte:02x}").expect("写入字符串不会失败");
    }
    Ok(version)
}

fn is_allowed_asset_name(file: &str) -> bool {
    file == PLAYLIST_FILE || file == INIT_FILE || is_media_segment_name(file)
}

pub(crate) fn is_media_segment_name(file: &str) -> bool {
    file.len() == 13
        && file.starts_with("seg_")
        && file.ends_with(".m4s")
        && file[4..9].bytes().all(|value| value.is_ascii_digit())
}

fn is_readable_nonempty_file(path: &Path) -> bool {
    File::open(path)
        .and_then(|file| file.metadata())
        .map(|metadata| metadata.is_file() && metadata.len() > 0)
        .unwrap_or(false)
}

fn remove_dir_if_exists(path: &Path) -> Result<()> {
    match fs::remove_dir_all(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => {
            Err(error).with_context(|| format!("无法清理 HLS 缓存目录：{}", path.display()))
        }
    }
}

fn concise_stderr(bytes: &[u8]) -> String {
    let text = String::from_utf8_lossy(bytes)
        .trim()
        .replace(['\r', '\n'], " ");
    if text.is_empty() {
        return "FFmpeg 未返回错误详情".to_owned();
    }
    text.chars().take(500).collect()
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};

    use tempfile::tempdir;
    use tokio::{
        sync::oneshot,
        time::{Duration, sleep, timeout},
    };

    use super::*;

    #[derive(Default)]
    struct FakeGenerator {
        calls: AtomicUsize,
        should_fail: bool,
    }

    impl HlsGenerator for FakeGenerator {
        fn generate(&self, _video_path: &Path, output_dir: &Path) -> Result<()> {
            self.calls.fetch_add(1, Ordering::SeqCst);
            if self.should_fail {
                bail!("模拟转码失败");
            }
            fs::write(output_dir.join(PLAYLIST_FILE), "#EXTM3U\n#EXT-X-ENDLIST\n")?;
            fs::write(output_dir.join(INIT_FILE), b"init")?;
            fs::write(output_dir.join("seg_00000.m4s"), b"segment")?;
            Ok(())
        }
    }

    struct BlockingGenerator {
        first: std::sync::Mutex<Option<(oneshot::Sender<PathBuf>, oneshot::Receiver<()>)>>,
    }

    impl HlsGenerator for BlockingGenerator {
        fn generate(&self, video_path: &Path, output_dir: &Path) -> Result<()> {
            if let Some((started, release)) = self.first.lock().unwrap().take() {
                started.send(video_path.to_owned()).unwrap();
                release.blocking_recv()?;
            }
            FakeGenerator::default().generate(video_path, output_dir)
        }
    }

    fn video_entry(root: &Path, id: &str) -> Arc<VideoEntry> {
        let video_path = root.join(format!("{id}.mp4"));
        let cover_path = root.join(format!("{id}.png"));
        fs::write(&video_path, b"video").expect("测试视频应创建成功");
        fs::write(&cover_path, b"cover").expect("测试封面应创建成功");
        Arc::new(VideoEntry {
            id: id.to_owned(),
            title: format!("视频{id}"),
            folder_path: String::new(),
            video_path: Some(video_path),
            cover_path,
            relative_video_path: format!("{id}.mp4"),
            published_hls_version: None,
        })
    }

    async fn wait_for_status(manager: &HlsManager, id: &str, expected: HlsStatus) {
        for _ in 0..100 {
            if manager.snapshot(id).await.status == expected {
                return;
            }
            sleep(Duration::from_millis(10)).await;
        }
        panic!("HLS 状态未在预期时间内变为 {expected:?}");
    }

    #[test]
    fn 仅允许固定清单和分片文件名() {
        assert!(is_allowed_asset_name("index.m3u8"));
        assert!(is_allowed_asset_name("init.mp4"));
        assert!(is_allowed_asset_name("seg_00042.m4s"));
        assert!(!is_allowed_asset_name("seg_42.m4s"));
        assert!(!is_allowed_asset_name("../index.m3u8"));
        assert!(!is_allowed_asset_name("other.mp4"));
    }

    #[tokio::test]
    async fn 完整生成后才发布可读取的版本化资源() {
        let root = tempdir().expect("临时目录应创建成功");
        let cache = root.path().join("hls-cache");
        let generator = Arc::new(FakeGenerator::default());
        let (_stop_tx, stop_rx) = watch::channel(false);
        let (manager, _worker) =
            HlsManager::start_with_generator(cache, 4, generator.clone(), stop_rx)
                .expect("HLS 管理器应启动成功");
        let entry = video_entry(root.path(), "video-1");

        manager.enqueue_entries(&[Arc::clone(&entry)]).await;
        wait_for_status(&manager, "video-1", HlsStatus::Ready).await;

        let snapshot = manager.snapshot("video-1").await;
        let version = snapshot.version.expect("就绪资源应包含版本");
        let playlist = manager
            .resolve_asset_path("video-1", &version, PLAYLIST_FILE)
            .await;
        assert!(playlist.is_some());
        let asset_dir = manager.incoming_asset_dir(&entry, &version).unwrap();
        assert!(asset_dir.ends_with(Path::new("未分类").join("video-1").join(&version)));
        assert!(asset_dir.join(PUBLISHED_ASSET_FILE).is_file());
        assert!(asset_dir.join("cover.png").is_file());
        assert!(!entry.video_path.as_ref().expect("应有源视频").exists());
        assert!(!entry.cover_path.exists());
        assert_eq!(generator.calls.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn 接管已有分片时补齐资产元数据且不重复转码() {
        let root = tempdir().expect("临时目录应创建成功");
        let cache = root.path().join("hls-cache");
        let entry = video_entry(root.path(), "video-1");
        let version = media_version(entry.video_path.as_ref().expect("应有源视频"))
            .expect("缓存版本应计算成功");
        let output_dir = cache.join("video-1").join(&version);
        fs::create_dir_all(&output_dir).expect("已有 HLS 目录应创建成功");
        fs::write(output_dir.join(PLAYLIST_FILE), "#EXTM3U\n#EXT-X-ENDLIST\n")
            .expect("清单应写入成功");
        fs::write(output_dir.join(INIT_FILE), b"init").expect("初始化片应写入成功");
        fs::write(output_dir.join("seg_00000.m4s"), b"segment").expect("分片应写入成功");
        let generator = Arc::new(FakeGenerator::default());
        let (_stop_tx, stop_rx) = watch::channel(false);
        let (manager, _worker) =
            HlsManager::start_with_generator(cache, 4, generator.clone(), stop_rx)
                .expect("HLS 管理器应启动成功");

        manager.enqueue_entries(&[Arc::clone(&entry)]).await;

        assert_eq!(manager.snapshot("video-1").await.status, HlsStatus::Ready);
        assert_eq!(generator.calls.load(Ordering::SeqCst), 0);
        assert!(output_dir.join(PUBLISHED_ASSET_FILE).is_file());
        assert!(output_dir.join("cover.png").is_file());
        assert!(!entry.video_path.as_ref().expect("应有源视频").exists());
        assert!(!entry.cover_path.exists());
    }

    #[tokio::test]
    async fn 嵌套分类转码后重启恢复封面与分片且不重复转码() {
        let root = tempdir().unwrap();
        let cache = root.path().join("hls-cache");
        let generator = Arc::new(FakeGenerator::default());
        let (_stop_tx, stop_rx) = watch::channel(false);
        let (manager, _worker) =
            HlsManager::start_with_generator(cache.clone(), 0, generator.clone(), stop_rx.clone())
                .unwrap();
        let mut entry = Arc::unwrap_or_clone(video_entry(root.path(), "video-1"));
        entry.folder_path = "早教/佩奇 英语".to_owned();
        entry.relative_video_path = "早教/佩奇 英语/第一集.mp4".to_owned();
        entry.id = crate::discovery::stable_id(&entry.relative_video_path);
        let entry = Arc::new(entry);
        manager.enqueue_entries(std::slice::from_ref(&entry)).await;
        wait_for_status(&manager, &entry.id, HlsStatus::Ready).await;
        let version = manager.snapshot(&entry.id).await.version.unwrap();
        let path = manager
            .resolve_asset_path(&entry.id, &version, PLAYLIST_FILE)
            .await
            .unwrap();
        assert!(
            path.ends_with(
                Path::new("早教/佩奇 英语")
                    .join(&entry.id)
                    .join(&version)
                    .join(PLAYLIST_FILE)
            )
        );
        let (entries, warnings) = crate::discovery::scan_published_assets(&cache).unwrap();
        assert!(warnings.is_empty(), "{warnings:?}");
        assert_eq!(entries.len(), 1);
        let entries: Vec<_> = entries.into_iter().map(Arc::new).collect();
        let (restarted, _worker) =
            HlsManager::start_with_generator(cache, 0, generator.clone(), stop_rx).unwrap();
        restarted.restore_published_entries(&entries).await;
        restarted.enqueue_entries(&entries).await;
        assert_eq!(
            restarted
                .resolve_asset_path(&entry.id, &version, PLAYLIST_FILE)
                .await,
            Some(path)
        );
        assert!(
            restarted
                .resolve_cover_path(&entry.id)
                .await
                .unwrap()
                .is_file()
        );
        assert_eq!(generator.calls.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn 成功扫描后跳过就绪项且能切换目录和版本() {
        let root = tempdir().unwrap();
        let cache = root.path().canonicalize().unwrap();
        let dir = crate::hls_migration::tests::create_legacy(&cache, "课程/第一集.mp4");
        let (_tx, rx) = watch::channel(false);
        let (manager, _worker) = HlsManager::start(cache.clone(), "ffmpeg".into(), 0, rx).unwrap();
        let scan = || {
            let (entries, warnings) = crate::discovery::scan_published_assets(&cache).unwrap();
            assert!(warnings.is_empty(), "{warnings:?}");
            assert_eq!(entries.len(), 1);
            entries.into_iter().map(Arc::new).collect::<Vec<_>>()
        };
        let entries = scan();
        let id = &entries[0].id;
        manager.restore_published_entries(&entries).await;
        // 扫描后移走分片，若重复访问磁盘就会把就绪状态错误降级。
        fs::rename(dir.join(INIT_FILE), dir.join("hold")).unwrap();
        manager.enqueue_entries(&entries).await;
        assert_eq!(manager.snapshot(id).await.status, HlsStatus::Ready);
        fs::rename(dir.join("hold"), dir.join(INIT_FILE)).unwrap();

        let parent = grouped_video_dir(&cache, "课程", id).unwrap();
        fs::create_dir_all(&parent).unwrap();
        let grouped = parent.join("version-1");
        fs::rename(&dir, &grouped).unwrap();
        manager.enqueue_entries(&scan()).await;
        assert_eq!(
            manager.resolve_cover_path(id).await,
            Some(grouped.join("cover.png"))
        );
        let next = parent.join("version-2");
        fs::rename(grouped, &next).unwrap();
        let manifest = next.join(PUBLISHED_ASSET_FILE);
        let mut data: PublishedAssetManifest =
            serde_json::from_slice(&fs::read(&manifest).unwrap()).unwrap();
        data.version = "version-2".into();
        fs::write(manifest, serde_json::to_vec(&data).unwrap()).unwrap();
        manager.enqueue_entries(&scan()).await;
        assert!(
            manager
                .resolve_asset_path(id, "version-1", INIT_FILE)
                .await
                .is_none()
        );
        assert_eq!(
            manager
                .resolve_asset_path(id, "version-2", "seg_00000.m4s")
                .await,
            Some(next.join("seg_00000.m4s"))
        );
    }

    #[tokio::test]
    async fn 并发目录批次无论新旧先后最终均使用新版资产() {
        let root = tempdir().unwrap();
        let cache = root.path().canonicalize().unwrap();
        let relative = "课程/第一集.mp4";
        let dir = crate::hls_migration::tests::create_legacy(&cache, relative);
        let scan = || {
            let (mut entries, warnings) = crate::discovery::scan_published_assets(&cache).unwrap();
            assert!(warnings.is_empty(), "{warnings:?}");
            [Arc::new(entries.pop().unwrap())]
        };
        let v1 = scan();
        let next = dir.with_file_name("version-2");
        fs::rename(&dir, &next).unwrap();
        let manifest = next.join(PUBLISHED_ASSET_FILE);
        let mut data: PublishedAssetManifest =
            serde_json::from_slice(&fs::read(&manifest).unwrap()).unwrap();
        data.version = "version-2".into();
        fs::write(manifest, serde_json::to_vec(&data).unwrap()).unwrap();
        let v2 = scan();
        crate::hls_migration::tests::create_legacy(&cache, relative);
        let id = &v1[0].id;

        for (first, second) in [((1, &v1), (2, &v2)), ((2, &v2), (1, &v1))] {
            let (_tx, rx) = watch::channel(false);
            let (manager, _worker) =
                HlsManager::start(cache.clone(), "ffmpeg".into(), 0, rx).unwrap();
            // 阻止首批回写，确保两个调用重叠，再按指定顺序驱动完成。
            let guard = manager.states.read().await;
            let mut a = std::pin::pin!(manager.enqueue_catalog_entries(first.0, first.1));
            let mut b = std::pin::pin!(manager.enqueue_catalog_entries(second.0, second.1));
            assert!(futures_util::poll!(&mut a).is_pending());
            assert!(futures_util::poll!(&mut b).is_pending());
            drop(guard);
            a.await;
            assert_eq!(
                manager.snapshot(id).await.version,
                first.1[0].published_hls_version
            );
            b.await;
            let latest = manager.snapshot(id).await;
            assert_eq!(latest.status, HlsStatus::Ready);
            assert_eq!(latest.version.as_deref(), Some("version-2"));
            assert_eq!(
                manager.resolve_asset_path(id, "version-2", INIT_FILE).await,
                Some(next.join(INIT_FILE))
            );
        }
    }

    #[tokio::test]
    async fn 异步批量校验不覆盖并发写入的新版本或同版本就绪状态() {
        let root = tempdir().unwrap();
        let cache = root.path().canonicalize().unwrap();
        let dir = crate::hls_migration::tests::create_legacy(&cache, "课程/第一集.mp4");
        let entries = crate::discovery::scan_published_assets(&cache)
            .unwrap()
            .0
            .into_iter()
            .map(Arc::new)
            .collect::<Vec<_>>();
        let id = &entries[0].id;
        let (_tx, rx) = watch::channel(false);
        let (manager, _worker) = HlsManager::start(cache, "ffmpeg".into(), 0, rx).unwrap();
        fs::remove_file(dir.join(INIT_FILE)).unwrap();
        for version in ["version-2", "version-1"] {
            manager.states.write().await.clear();
            let guard = manager.states.read().await;
            let mut pending = std::pin::pin!(manager.enqueue_entries(&entries));
            // 在已取得读快照、尚未回写的时刻暂停此批任务。
            assert!(futures_util::poll!(&mut pending).is_pending());
            drop(guard);
            let newer = HlsState {
                version: version.into(),
                status: HlsStatus::Ready,
                asset_dir: dir.with_file_name(version),
            };
            manager
                .states
                .write()
                .await
                .insert(id.clone(), newer.clone());
            pending.await;
            assert_eq!(manager.states.read().await.get(id), Some(&newer));
        }
    }

    #[tokio::test]
    async fn 新旧布局恢复均不转码且使用真实资产路径() {
        let temporary = tempdir().unwrap();
        let cache = temporary.path().canonicalize().unwrap();
        let old_version = crate::hls_migration::tests::create_legacy(&cache, "课程/第一集.mp4");
        let grouped_version = crate::hls_migration::tests::create_legacy(&cache, "课程/第二集.mp4");
        let grouped_parent = grouped_video_dir(
            &cache,
            "课程",
            &crate::discovery::stable_id("课程/第二集.mp4"),
        )
        .unwrap();
        fs::create_dir_all(grouped_parent.parent().unwrap()).unwrap();
        fs::rename(grouped_version.parent().unwrap(), &grouped_parent).unwrap();
        let (entries, warnings) = crate::discovery::scan_published_assets(&cache).unwrap();
        assert!(warnings.is_empty());
        assert_eq!(entries.len(), 2);
        let entries: Vec<_> = entries.into_iter().map(Arc::new).collect();
        let generator = Arc::new(FakeGenerator::default());
        let (_stop_tx, stop_rx) = watch::channel(false);
        let (manager, _worker) =
            HlsManager::start_with_generator(cache, 0, generator.clone(), stop_rx).unwrap();
        manager.restore_published_entries(&entries).await;
        manager.enqueue_entries(&entries).await;
        for entry in &entries {
            let path = manager
                .resolve_asset_path(&entry.id, "version-1", PLAYLIST_FILE)
                .await
                .unwrap();
            assert_eq!(path.parent(), entry.cover_path.parent());
        }
        assert!(old_version.exists());
        assert_eq!(generator.calls.load(Ordering::SeqCst), 0);
    }

    #[tokio::test]
    async fn 旧布局视频重新投放发布后不会留下可复现的旧版本() {
        let root = tempdir().unwrap();
        let cache = root.path().join("hls-cache");
        let legacy = crate::hls_migration::tests::create_legacy(&cache, "课程/第一集.mp4");
        let mut entry = Arc::unwrap_or_clone(video_entry(root.path(), "video-1"));
        entry.folder_path = "课程".to_owned();
        entry.relative_video_path = "课程/第一集.mp4".to_owned();
        entry.id = crate::discovery::stable_id(&entry.relative_video_path);
        let entry = Arc::new(entry);
        let (_stop_tx, stop_rx) = watch::channel(false);
        let (manager, _worker) = HlsManager::start_with_generator(
            cache.clone(),
            0,
            Arc::new(FakeGenerator::default()),
            stop_rx,
        )
        .unwrap();
        manager.enqueue_entries(std::slice::from_ref(&entry)).await;
        wait_for_status(&manager, &entry.id, HlsStatus::Ready).await;
        assert!(!legacy.exists());
        assert_eq!(
            crate::discovery::scan_published_assets(&cache)
                .unwrap()
                .0
                .len(),
            1
        );
        fs::remove_dir_all(cache.join("课程")).unwrap();
        assert!(
            crate::discovery::scan_published_assets(&cache)
                .unwrap()
                .0
                .is_empty()
        );
    }

    #[tokio::test]
    async fn 转码失败不会暴露半成品资源() {
        let root = tempdir().expect("临时目录应创建成功");
        let generator = Arc::new(FakeGenerator {
            calls: AtomicUsize::new(0),
            should_fail: true,
        });
        let (_stop_tx, stop_rx) = watch::channel(false);
        let (manager, _worker) =
            HlsManager::start_with_generator(root.path().join("hls-cache"), 4, generator, stop_rx)
                .expect("HLS 管理器应启动成功");
        let entry = video_entry(root.path(), "video-1");

        manager.enqueue_entries(&[entry]).await;
        wait_for_status(&manager, "video-1", HlsStatus::Failed).await;

        let snapshot = manager.snapshot("video-1").await;
        assert!(snapshot.version.is_none());
        assert!(
            manager
                .resolve_asset_path("video-1", "invalid", PLAYLIST_FILE)
                .await
                .is_none()
        );
    }

    #[tokio::test]
    async fn 预热数量限制不会启动范围外的视频转码() {
        let root = tempdir().expect("临时目录应创建成功");
        let generator = Arc::new(FakeGenerator::default());
        let (_stop_tx, stop_rx) = watch::channel(false);
        let (manager, _worker) = HlsManager::start_with_generator(
            root.path().join("hls-cache"),
            1,
            generator.clone(),
            stop_rx,
        )
        .expect("HLS 管理器应启动成功");
        let first = video_entry(root.path(), "video-1");
        let second = video_entry(root.path(), "video-2");

        manager.enqueue_entries(&[first, second]).await;
        wait_for_status(&manager, "video-1", HlsStatus::Ready).await;

        assert_eq!(manager.snapshot("video-2").await.status, HlsStatus::Pending);
        assert_eq!(generator.calls.load(Ordering::SeqCst), 1);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn 转码队列满载时不阻塞正式资产同步且后续扫描能补位() {
        let root = tempdir().unwrap();
        let (started_tx, started_rx) = oneshot::channel();
        let (release_tx, release_rx) = oneshot::channel();
        let generator = Arc::new(BlockingGenerator {
            first: std::sync::Mutex::new(Some((started_tx, release_rx))),
        });
        let (stop_tx, stop_rx) = watch::channel(false);
        let (manager, worker) =
            HlsManager::start_with_generator(root.path().join("hls-cache"), 0, generator, stop_rx)
                .unwrap();
        let mut entries = (1..=66)
            .map(|i| video_entry(root.path(), &format!("video-{i}")))
            .collect::<Vec<_>>();
        let limit = Duration::from_secs(2);
        timeout(limit, manager.enqueue_catalog_entries(1, &entries))
            .await
            .expect("满载时应立即结束入队");
        let first = timeout(limit, started_rx).await.unwrap().unwrap();
        assert_eq!(Some(&first), entries[0].video_path.as_ref());
        assert_eq!(manager.sender.capacity(), 0);
        for entry in &entries[..65] {
            assert_eq!(
                manager.snapshot(&entry.id).await.status,
                HlsStatus::Processing
            );
        }
        let overflow = Arc::clone(&entries[65]);
        assert_eq!(
            manager.snapshot(&overflow.id).await.status,
            HlsStatus::Pending
        );

        let dir = crate::hls_migration::tests::create_legacy(&manager.cache_dir, "课程/第一集.mp4");
        let (mut assets, warnings) =
            crate::discovery::scan_published_assets(&manager.cache_dir).unwrap();
        assert!(warnings.is_empty(), "{warnings:?}");
        let asset = Arc::new(assets.pop().unwrap());
        entries.push(Arc::clone(&asset));
        timeout(limit, manager.enqueue_catalog_entries(2, &entries))
            .await
            .expect("满载时应立即同步新发布的正式资产");
        assert_eq!(manager.snapshot(&asset.id).await.status, HlsStatus::Ready);
        for file in [PLAYLIST_FILE, "seg_00000.m4s"] {
            assert_eq!(
                manager
                    .resolve_asset_path(&asset.id, "version-1", file)
                    .await,
                Some(dir.join(file))
            );
        }
        assert_eq!(
            manager.snapshot(&overflow.id).await.status,
            HlsStatus::Pending
        );

        release_tx.send(()).unwrap();
        // 等第二个任务完成，确保队列已腾出空位。
        wait_for_status(&manager, &entries[1].id, HlsStatus::Ready).await;
        manager
            .enqueue_catalog_entries(3, std::slice::from_ref(&overflow))
            .await;
        for entry in &entries[..66] {
            wait_for_status(&manager, &entry.id, HlsStatus::Ready).await;
        }
        stop_tx.send(true).unwrap();
        worker.await.unwrap();
    }

    #[test]
    fn 视频内容变化会生成新的缓存版本() {
        let root = tempdir().expect("临时目录应创建成功");
        let video = root.path().join("video.mp4");
        fs::write(&video, b"first").expect("测试视频应创建成功");
        let first = media_version(&video).expect("首次版本应计算成功");

        fs::write(&video, b"second-version").expect("测试视频应更新成功");
        let second = media_version(&video).expect("更新版本应计算成功");

        assert_ne!(first, second);
    }

    #[test]
    fn 源文件版本已变化时清理不会误删新版源文件() {
        let root = tempdir().expect("临时目录应创建成功");
        let video = root.path().join("lesson.mp4");
        let cover = root.path().join("lesson.png");
        fs::write(&video, b"v1-video").expect("旧源视频应创建成功");
        fs::write(&cover, b"v1-cover").expect("旧封面应创建成功");
        let old_version = media_version(&video).expect("旧版本应计算成功");
        let entry = VideoEntry {
            id: "v-reupload".to_owned(),
            title: "课程".to_owned(),
            folder_path: String::new(),
            video_path: Some(video.clone()),
            cover_path: cover.clone(),
            relative_video_path: "lesson.mp4".to_owned(),
            published_hls_version: None,
        };

        // 同路径替换为新版本后，旧版本的清理逻辑必须保留新文件。
        fs::write(&video, b"v2-replacement-video").expect("新源视频应创建成功");
        cleanup_incoming_source(&entry, &old_version);
        assert!(video.exists(), "新版源视频不应被旧任务误删");
        assert!(cover.exists(), "新版同名封面不应被旧任务误删");

        // 使用最新版本号清理时应正常删除。
        let new_version = media_version(&video).expect("新版本应计算成功");
        cleanup_incoming_source(&entry, &new_version);
        assert!(!video.exists(), "当前版本源视频应被清理");
        assert!(!cover.exists(), "当前版本同名封面应被清理");
    }

    #[tokio::test]
    async fn 同版本已有产物再次扫描会清理残留源文件且不占用预热名额() {
        let media = tempdir().expect("媒体目录应创建成功");
        let cache = tempdir().expect("缓存目录应创建成功");
        let video_a = media.path().join("a.mp4");
        let cover_a = media.path().join("a.png");
        let video_b = media.path().join("b.mp4");
        let cover_b = media.path().join("b.png");
        fs::write(&video_a, b"video-a").unwrap();
        fs::write(&cover_a, b"cover-a").unwrap();
        fs::write(&video_b, b"video-b").unwrap();
        fs::write(&cover_b, b"cover-b").unwrap();

        let entry_a = Arc::new(VideoEntry {
            id: "id-a".to_owned(),
            title: "A".to_owned(),
            folder_path: String::new(),
            video_path: Some(video_a.clone()),
            cover_path: cover_a.clone(),
            relative_video_path: "a.mp4".to_owned(),
            published_hls_version: None,
        });
        let entry_b = Arc::new(VideoEntry {
            id: "id-b".to_owned(),
            title: "B".to_owned(),
            folder_path: String::new(),
            video_path: Some(video_b.clone()),
            cover_path: cover_b.clone(),
            relative_video_path: "b.mp4".to_owned(),
            published_hls_version: None,
        });

        let (stop_tx, stop_rx) = watch::channel(false);
        let (manager, worker) = HlsManager::start_with_generator(
            cache.path().to_path_buf(),
            1,
            Arc::new(FakeGenerator::default()),
            stop_rx,
        )
        .unwrap();

        // 先为 A 写入已有完整产物及内存 Ready 状态，但模拟其源文件尚未清理。
        let version_a = media_version(&video_a).unwrap();
        let dir_a = manager.incoming_asset_dir(&entry_a, &version_a).unwrap();
        fs::create_dir_all(&dir_a).unwrap();
        fs::write(dir_a.join(PLAYLIST_FILE), "#EXTM3U\n#EXT-X-ENDLIST\n").unwrap();
        fs::write(dir_a.join(INIT_FILE), b"init").unwrap();
        fs::write(dir_a.join("seg_00000.m4s"), b"seg").unwrap();
        manager.states.write().await.insert(
            entry_a.id.clone(),
            HlsState {
                version: version_a,
                status: HlsStatus::Ready,
                asset_dir: dir_a,
            },
        );

        manager.enqueue_entries(&[entry_a, entry_b.clone()]).await;
        assert!(!video_a.exists(), "残留源文件 A 应在再次扫描时被清理");
        wait_for_status(&manager, &entry_b.id, HlsStatus::Ready).await;

        stop_tx.send(true).unwrap();
        worker.await.unwrap();
    }
}
