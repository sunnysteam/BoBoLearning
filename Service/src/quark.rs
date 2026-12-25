use std::{
    collections::{BTreeMap, HashMap, HashSet, VecDeque},
    env, fmt, fs, io,
    path::{Path, PathBuf},
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

use anyhow::{Context, Result, bail};
use axum::body::Bytes;
use futures_util::{StreamExt, stream};
use reqwest::{
    Client, Method, Response, StatusCode, Url,
    header::{
        ACCEPT_RANGES, CONTENT_LENGTH, CONTENT_RANGE, CONTENT_TYPE, COOKIE, HeaderMap, HeaderValue,
        IF_MODIFIED_SINCE, IF_NONE_MATCH, RANGE, REFERER, SET_COOKIE, USER_AGENT,
    },
};
use serde::{Deserialize, Deserializer, de::DeserializeOwned};
use serde_json::{Value, json};
use tokio::sync::{Mutex, Semaphore, watch};

use crate::{
    api::cloud_filename,
    cloud::{
        CloudContentResponse, CloudMediaItem, CloudMediaKind, ConditionalHeaders,
        PreparedCloudMediaEntry, PreparedEarlyLearningVideo,
    },
    edge::EdgeRelay,
};

const API_BASE_URL: &str = "https://drive-pc.quark.cn/1/clouddrive/";
const ACCOUNT_INFO_URL: &str = "https://pan.quark.cn/account/info";
const REFERER_VALUE: &str = "https://pan.quark.cn/";
const USER_AGENT_VALUE: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/3.14.2 Chrome/112.0.5615.165 Electron/24.1.3.8 Safari/537.36 Channel/pckk_other_ch";
const PATH_LIST: &str = "file/info/path_list";
const PAGE_SIZE: usize = 200;
const DEFAULT_CATALOG_CACHE_SECS: u64 = 60;
const MISSING_ID_TTL: Duration = Duration::from_secs(15);
const DEFAULT_LINK_CACHE_SECS: u64 = 120;
const MAX_RECURSIVE_DIRECTORIES: usize = 10_000;
const MP4_PROBE_PREFIX_BYTES: u64 = 256 * 1024;
const MAX_MP4_BOX_HOPS: usize = 16;
const MP4_TRAILING_PROBE_BYTES: u64 = 128;
const PARALLEL_STREAM_THRESHOLD_BYTES: u64 = 8 * 1024 * 1024;
const PARALLEL_STREAM_LEAD_IN_BYTES: u64 = 256 * 1024;
const PARALLEL_STREAM_CHUNK_BYTES: u64 = 4 * 1024 * 1024;
const PARALLEL_STREAM_CONCURRENCY: usize = 3;
const GLOBAL_CHUNK_LIMIT: usize = 12;
const PARALLEL_STREAM_ATTEMPTS: usize = 3;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum QuarkCatalogScope {
    Cloud,
    EarlyLearning,
}

/// 已通过夸克目录接口校验的只读媒体条目。
#[derive(Clone, Debug)]
pub(crate) struct QuarkMediaEntry {
    scope: QuarkCatalogScope,
    folder_path: String,
    item: CloudMediaItem,
    thumbnail_source: Option<Url>,
}

impl QuarkMediaEntry {
    pub(crate) fn early_learning_video(&self) -> PreparedEarlyLearningVideo {
        let name = &self.item.file_name;
        let title = match name.rsplit_once('.') {
            Some((stem, ext))
                if !stem.is_empty() && is_video_extension(&ext.to_ascii_lowercase()) =>
            {
                stem
            }
            _ => name,
        };
        PreparedEarlyLearningVideo {
            item: self.item.clone(),
            title: title.to_owned(),
            folder_path: self.folder_path.clone(),
        }
    }
}

/// 不包含上游 URL、文件名或 Cookie 的安全错误。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum QuarkCloudError {
    NotFound,
    Unauthorized,
    RootNotFound,
    RateLimited,
    Unavailable,
}

impl fmt::Display for QuarkCloudError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(match self {
            Self::NotFound => "没有找到这个夸克网盘文件",
            Self::Unauthorized => "夸克网盘登录已失效，请重新复制 Cookie",
            Self::RootNotFound => "夸克网盘目标目录不存在",
            Self::RateLimited => "夸克网盘访问过于频繁，请稍后再试",
            Self::Unavailable => "夸克网盘暂时不可用，请稍后再试",
        })
    }
}

impl std::error::Error for QuarkCloudError {}

/// 夸克网盘只读客户端，统一管理 Cookie 滚动续期、目录缓存与 Range 代理。
#[derive(Clone)]
pub struct QuarkCloud {
    inner: Arc<QuarkCloudInner>,
}

struct QuarkCloudInner {
    etag_boot_nonce: String,
    api_client: Client,
    media_client: Client,
    api_base_url: Url,
    account_info_url: Url,
    root_path: String,
    early_learning_path: String,
    cookie_store: CookieStore,
    api_request_lock: Mutex<()>,
    in_flight_catalog: Mutex<Option<Flight<Arc<CatalogSnapshot>>>>,
    catalog: Mutex<Option<Arc<CatalogSnapshot>>>,
    missing_ids: Mutex<HashMap<String, (u64, Instant)>>,
    cache_ttl: Duration,
    resolved_links: Mutex<HashMap<String, ResolvedLinkCacheEntry>>,
    in_flight_links: Mutex<HashMap<String, Flight<Url>>>,
    link_cache_ttl: Duration,
    playable_sizes: Mutex<HashMap<String, PlayableSizeCacheEntry>>,
    in_flight_probes: Mutex<ProbeFlights>,
    prewarm_permits: Arc<Semaphore>,
    chunk_semaphore: Arc<Semaphore>,
    edge_relay: Option<EdgeRelay>,
}

/// 仅提供给受签名保护的边缘节点，不进入浏览器或普通媒体列表响应。
pub struct QuarkEdgeLease {
    pub url: Url,
    pub puus: String,
    pub playable_size: u64,
}

/// Android 客户端直连租约；额外提供剔除手机私有尾部后的真实可播放长度。
pub struct QuarkAndroidLease {
    pub url: Url,
    pub puus: String,
    pub playable_size: u64,
}

// 每轮只发布一次结果。独立任务负责发布和清理，首个请求断开不会挂起其他等待者。
type Flight<T> = watch::Receiver<Option<Result<T, QuarkCloudError>>>;
type ProbeFlights = HashMap<(String, u64), Flight<(u64, Url)>>;

async fn wait_for_flight<T: Clone>(mut flight: Flight<T>) -> Result<T, QuarkCloudError> {
    flight
        .changed()
        .await
        .map_err(|_| QuarkCloudError::Unavailable)?;
    flight
        .borrow()
        .clone()
        .ok_or(QuarkCloudError::Unavailable)?
}

pub(crate) struct CatalogSnapshot {
    pub generation: u64,
    pub videos: Vec<PreparedCloudMediaEntry>,
    pub photos: Vec<PreparedCloudMediaEntry>,
    pub early_learning_videos: Vec<PreparedEarlyLearningVideo>,
    // 刷新批次独立于业务代次，缩略图换签时仍能合并强刷并隔离负缓存。
    revision: u64,
    loaded_at: Instant,
    entries: Vec<QuarkMediaEntry>,
    index_by_id: HashMap<String, usize>,
}

impl CatalogSnapshot {
    pub(crate) fn find(
        &self,
        id: &str,
        scope: QuarkCatalogScope,
        kind: CloudMediaKind,
    ) -> Option<&QuarkMediaEntry> {
        self.get(id)
            .filter(|entry| entry.scope == scope && entry.item.kind == kind)
    }

    fn get(&self, id: &str) -> Option<&QuarkMediaEntry> {
        self.index_by_id.get(id).map(|&index| &self.entries[index])
    }
}

#[derive(Clone)]
struct ResolvedLinkCacheEntry {
    url: Url,
    loaded_at: Instant,
}

#[derive(Clone, Copy)]
struct PlayableSizeCacheEntry {
    source_size: u64,
    playable_size: u64,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum SanitizedRange {
    Full { start: u64, end: u64 },
    Partial { start: u64, end: u64 },
    Unsatisfiable,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
struct ByteRange {
    start: u64,
    end: u64,
}

#[derive(Clone)]
struct CookieStore {
    inner: Arc<CookieStoreInner>,
}

struct CookieStoreInner {
    path: PathBuf,
    values: Mutex<BTreeMap<String, String>>,
    version: AtomicU64,
    persisted_version: AtomicU64,
    persist_lock: Mutex<()>,
    temp_seq: AtomicU64,
}

#[derive(Deserialize)]
struct ApiEnvelope<T> {
    #[serde(default)]
    code: Value,
    #[serde(default)]
    message: String,
    data: Option<T>,
}

#[derive(Deserialize)]
struct AccountData {
    #[serde(default)]
    nickname: String,
}

#[derive(Deserialize)]
struct PathInfo {
    fid: Option<String>,
}

#[derive(Deserialize)]
struct ListData {
    list: Vec<ListEntry>,
}

#[derive(Clone, Deserialize)]
struct ListEntry {
    fid: String,
    #[serde(default)]
    file_name: String,
    #[serde(default)]
    size: i64,
    #[serde(default)]
    updated_at: i64,
    #[serde(default)]
    dir: bool,
    #[serde(default)]
    file_type: i32,
    #[serde(default, deserialize_with = "deserialize_string_or_default")]
    obj_category: String,
    #[serde(default, deserialize_with = "deserialize_string_or_default")]
    format_type: String,
    #[serde(default, deserialize_with = "deserialize_string_or_default")]
    thumbnail: String,
    #[serde(default, deserialize_with = "deserialize_string_or_default")]
    big_thumbnail: String,
    #[serde(default, deserialize_with = "deserialize_string_or_default")]
    preview_url: String,
}

#[derive(Deserialize)]
struct DownloadInfo {
    download_url: String,
}

impl QuarkCloud {
    /// 接口回归使用固定目录快照，不读取真实 Cookie 或请求外部网盘。
    #[cfg(test)]
    pub(crate) async fn with_cached_items_for_tests(items: Vec<CloudMediaItem>) -> Self {
        let cloud = Self::build(
            ("/test".into(), "/菠萝早教".into()),
            CookieStore::new(PathBuf::new(), BTreeMap::new()),
            Url::parse("http://127.0.0.1:1/").unwrap(),
            Url::parse("http://127.0.0.1:1/account").unwrap(),
            Duration::from_secs(3600),
            Duration::from_secs(60),
            None,
        )
        .unwrap();
        cloud
            .publish_catalog(
                items
                    .into_iter()
                    .map(|item| QuarkMediaEntry {
                        scope: QuarkCatalogScope::Cloud,
                        folder_path: String::new(),
                        item,
                        thumbnail_source: None,
                    })
                    .collect(),
            )
            .await;
        cloud
    }

    #[cfg(test)]
    pub(crate) async fn publish_video_for_tests(&self, scope: QuarkCatalogScope) {
        self.publish_catalog(vec![QuarkMediaEntry {
            scope,
            folder_path: match scope {
                QuarkCatalogScope::EarlyLearning => "课程/启蒙".into(),
                QuarkCatalogScope::Cloud => String::new(),
            },
            item: CloudMediaItem {
                id: "video".into(),
                file_name: "颜色.MP4".into(),
                size_bytes: 1024,
                modified_at: 1_700_000_000,
                kind: CloudMediaKind::Video,
            },
            thumbnail_source: None,
        }])
        .await;
    }

    /// 根据环境变量初始化；未启用时返回 `None`。
    pub async fn from_env() -> Result<Option<Self>> {
        if !parse_bool_env("BOBO_QUARK_ENABLED", false)? {
            return Ok(None);
        }

        let roots = catalog_roots(
            env::var("BOBO_QUARK_ROOT_PATH").unwrap_or_else(|_| "/菠萝乐园".to_owned()),
            env::var("BOBO_QUARK_EARLY_LEARNING_PATH").unwrap_or_else(|_| "/菠萝早教".to_owned()),
        )?;
        let cookie_path = env::var_os("BOBO_QUARK_COOKIE_PATH")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                    .join("quark-auth")
                    .join("cookie.txt")
            });
        let cache_secs = parse_u64_env("BOBO_QUARK_CACHE_SECS", DEFAULT_CATALOG_CACHE_SECS)?;
        let link_cache_secs = parse_u64_env("BOBO_QUARK_LINK_CACHE_SECS", DEFAULT_LINK_CACHE_SECS)?;
        let cookie_store = CookieStore::load(cookie_path).await?;
        let edge_relay = EdgeRelay::from_env()?;
        Self::build(
            roots,
            cookie_store,
            Url::parse(API_BASE_URL).expect("固定夸克 API 地址应有效"),
            Url::parse(ACCOUNT_INFO_URL).expect("固定夸克账户地址应有效"),
            Duration::from_secs(cache_secs),
            Duration::from_secs(link_cache_secs),
            edge_relay,
        )
        .map(Some)
    }

    fn build(
        (root_path, early_learning_path): (String, String),
        cookie_store: CookieStore,
        api_base_url: Url,
        account_info_url: Url,
        cache_ttl: Duration,
        link_cache_ttl: Duration,
        edge_relay: Option<EdgeRelay>,
    ) -> Result<Self> {
        let api_client = Client::builder()
            .connect_timeout(Duration::from_secs(10))
            .timeout(Duration::from_secs(30))
            .redirect(reqwest::redirect::Policy::limited(5))
            .build()
            .context("无法初始化夸克网盘 API 客户端")?;
        let media_client = Client::builder()
            .connect_timeout(Duration::from_secs(10))
            .read_timeout(Duration::from_secs(30))
            .redirect(reqwest::redirect::Policy::limited(10))
            .build()
            .context("无法初始化夸克网盘媒体客户端")?;
        Ok(Self {
            inner: Arc::new(QuarkCloudInner {
                etag_boot_nonce: format!("{:016x}", rand::random::<u64>()),
                api_client,
                media_client,
                api_base_url,
                account_info_url,
                root_path,
                early_learning_path,
                cookie_store,
                api_request_lock: Mutex::new(()),
                in_flight_catalog: Mutex::new(None),
                catalog: Mutex::new(None),
                missing_ids: Mutex::new(HashMap::new()),
                cache_ttl,
                resolved_links: Mutex::new(HashMap::new()),
                in_flight_links: Mutex::new(HashMap::new()),
                link_cache_ttl,
                playable_sizes: Mutex::new(HashMap::new()),
                in_flight_probes: Mutex::new(HashMap::new()),
                prewarm_permits: Arc::new(Semaphore::new(4)),
                chunk_semaphore: Arc::new(Semaphore::new(GLOBAL_CHUNK_LIMIT)),
                edge_relay,
            }),
        })
    }

    pub fn root_path(&self) -> &str {
        &self.inner.root_path
    }

    pub fn early_learning_path(&self) -> &str {
        &self.inner.early_learning_path
    }

    pub(crate) async fn catalog_snapshot(
        &self,
    ) -> Result<(&str, Arc<CatalogSnapshot>), QuarkCloudError> {
        Ok((&self.inner.etag_boot_nonce, self.load_catalog().await?))
    }

    pub(crate) fn etag_boot_nonce(&self) -> &str {
        &self.inner.etag_boot_nonce
    }

    /// 仅供列表展示，媒体访问和归属校验仍须等待软过期目录刷新。
    pub async fn catalog_snapshot_swr(&self) -> Result<Arc<CatalogSnapshot>, QuarkCloudError> {
        let ttl = self.inner.cache_ttl;
        if !ttl.is_zero()
            && let Some(snapshot) = self.inner.catalog.lock().await.as_ref()
        {
            let age = snapshot.loaded_at.elapsed();
            if age < ttl {
                return Ok(Arc::clone(snapshot));
            }
            let hard_ttl = ttl.saturating_mul(10).max(Duration::from_secs(600));
            if age < hard_ttl {
                let cloud = self.clone();
                tokio::spawn(async move {
                    let _ = cloud.refresh_catalog(None).await;
                });
                return Ok(Arc::clone(snapshot));
            }
        }
        self.refresh_catalog(None).await
    }

    #[cfg(test)]
    pub async fn list_media(
        &self,
        kind: CloudMediaKind,
    ) -> std::result::Result<Vec<CloudMediaItem>, QuarkCloudError> {
        let items = self
            .load_catalog()
            .await?
            .entries
            .iter()
            .filter(|entry| entry.scope == QuarkCatalogScope::Cloud && entry.item.kind == kind)
            .map(|entry| entry.item.clone())
            .collect::<Vec<_>>();
        Ok(items)
    }

    pub async fn find_media(
        &self,
        kind: CloudMediaKind,
        id: &str,
    ) -> Result<Option<CloudMediaItem>, QuarkCloudError> {
        Ok(self
            .load_catalog()
            .await?
            .find(id, QuarkCatalogScope::Cloud, kind)
            .map(|entry| entry.item.clone()))
    }

    pub async fn ensure_entry(&self, id: &str) -> std::result::Result<(), QuarkCloudError> {
        self.find_entry(id).await.map(|_| ())
    }

    pub fn supports_edge_direct(&self) -> bool {
        self.inner.edge_relay.is_some()
    }

    pub fn prewarm_edge_lease(&self, id: String) {
        if !self.supports_edge_direct() {
            return;
        }
        let Ok(permit) = self.inner.prewarm_permits.clone().try_acquire_owned() else {
            return;
        };
        let cloud = self.clone();
        tokio::spawn(async move {
            let _permit = permit;
            let _ = cloud.edge_lease(&id, false).await;
        });
    }

    /// 为已登录用户生成不包含夸克凭据的短时边缘播放地址。
    pub async fn edge_content_url(
        &self,
        id: &str,
    ) -> std::result::Result<Option<Url>, QuarkCloudError> {
        self.ensure_entry(id).await?;
        self.inner
            .edge_relay
            .as_ref()
            .map(|relay| {
                relay
                    .playback_url(id)
                    .map_err(|_| QuarkCloudError::Unavailable)
            })
            .transpose()
    }

    /// 校验 Worker 的内部请求；失败时不透露票据、文件或凭据是否存在。
    pub fn verify_edge_resolve_request(
        &self,
        id: &str,
        expires: u64,
        ticket: &str,
        force_refresh: bool,
        headers: &HeaderMap,
    ) -> bool {
        self.inner.edge_relay.as_ref().is_some_and(|relay| {
            relay.verify_resolve_request(id, expires, ticket, force_refresh, headers)
        })
    }

    /// 获取边缘节点单次回源所需的最小凭据，只暴露 `__puus`。
    pub async fn edge_lease(
        &self,
        id: &str,
        force_refresh: bool,
    ) -> std::result::Result<QuarkEdgeLease, QuarkCloudError> {
        let (entry, _) = self.find_entry(id).await?;
        let url = self.resolve_download_url(id, force_refresh).await?;
        let (playable_size, url) = self.resolve_playable_size(&entry, url).await?;
        let puus = self
            .inner
            .cookie_store
            .value("__puus")
            .await
            .filter(|value| !value.is_empty())
            .ok_or(QuarkCloudError::Unauthorized)?;
        Ok(QuarkEdgeLease {
            url,
            puus,
            playable_size,
        })
    }

    /// 获取 Android 客户端直连所需信息。可播放长度由服务端统一探测，避免播放器
    /// 读取华为等设备写入 MP4 尾部的私有调试数据。
    pub async fn android_lease(
        &self,
        id: &str,
        force_refresh: bool,
    ) -> std::result::Result<QuarkAndroidLease, QuarkCloudError> {
        let (entry, _) = self.find_entry(id).await?;
        let url = self.resolve_download_url(id, force_refresh).await?;
        let (playable_size, url) = self.resolve_playable_size(&entry, url).await?;
        let puus = self
            .inner
            .cookie_store
            .value("__puus")
            .await
            .filter(|value| !value.is_empty())
            .ok_or(QuarkCloudError::Unauthorized)?;
        Ok(QuarkAndroidLease {
            url,
            puus,
            playable_size,
        })
    }

    /// 代理夸克缩略图；上游拒绝 HEAD 时改用 GET，Axum 会自动移除响应体。
    pub async fn proxy_thumbnail(
        &self,
        id: &str,
        method: Method,
        conditional: ConditionalHeaders<'_>,
    ) -> std::result::Result<Response, QuarkCloudError> {
        let (mut entry, revision) = self.find_entry(id).await?;
        let upstream_method = if method == Method::HEAD {
            Method::GET
        } else {
            method
        };
        for attempt in 0..2 {
            let source = match entry.thumbnail_source.clone() {
                Some(source) => source,
                None if entry.item.kind == CloudMediaKind::Photo => {
                    self.resolve_download_url(id, false).await?
                }
                None => return Err(QuarkCloudError::NotFound),
            };
            let response = self
                .send_media_request_with_headers(
                    upstream_method.clone(),
                    source.clone(),
                    None,
                    conditional,
                )
                .await?;
            if response.status() == StatusCode::NOT_MODIFIED {
                return Ok(response);
            }
            if is_stale_media_status(response.status()) {
                if attempt != 0 {
                    return Err(QuarkCloudError::Unauthorized);
                }
                self.invalidate_download_url_if_matches(id, &source).await;
                entry = self
                    .refresh_catalog(Some(revision))
                    .await?
                    .get(id)
                    .cloned()
                    .ok_or(QuarkCloudError::NotFound)?;
                continue;
            }
            return Ok(response);
        }
        Err(QuarkCloudError::Unavailable)
    }

    /// 代理原始图片或视频；同时裁掉部分手机 MP4 末尾的私有调试数据。
    pub async fn proxy_content(
        &self,
        id: &str,
        method: Method,
        range: Option<&str>,
    ) -> std::result::Result<CloudContentResponse, QuarkCloudError> {
        let (entry, _) = self.find_entry(id).await?;
        let initial_url = self.resolve_download_url(id, false).await?;
        let (playable_size, mut url) = self.resolve_playable_size(&entry, initial_url).await?;
        for attempt in 0..2 {
            let sanitized = (entry.item.kind == CloudMediaKind::Video && playable_size > 0)
                .then(|| sanitize_range(range, playable_size));
            if method == Method::GET
                && let Some(plan) = sanitized
                && stream_range_length(plan) >= PARALLEL_STREAM_THRESHOLD_BYTES
            {
                let (start, end, status, content_range) = stream_metadata(plan, playable_size);
                let lead_end = start
                    .saturating_add(PARALLEL_STREAM_LEAD_IN_BYTES - 1)
                    .min(end);
                let lead_range = ByteRange {
                    start,
                    end: lead_end,
                };
                let lead_len = lead_end - start + 1;
                let lead_header = format!("bytes={start}-{lead_end}");
                let response = self
                    .send_media_request(Method::GET, url.clone(), Some(&lead_header))
                    .await?;
                let valid_lead = response.status() == StatusCode::PARTIAL_CONTENT
                    && response_range(&response) == Some(lead_range)
                    && response.content_length().is_none_or(|len| len == lead_len);
                if attempt == 0 && (!valid_lead || is_stale_media_status(response.status())) {
                    drop(response);
                    self.invalidate_download_url_if_matches(id, &url).await;
                    url = self.resolve_download_url(id, false).await?;
                    continue;
                }
                if !valid_lead {
                    return Err(QuarkCloudError::Unavailable);
                }
                let content_type = response
                    .headers()
                    .get(CONTENT_TYPE)
                    .and_then(|value| value.to_str().ok())
                    .map(str::to_owned)
                    .or_else(|| video_content_type(&entry.item.file_name));
                return Ok(CloudContentResponse::Streamed {
                    stream: self.lead_in_then_parallel_stream(
                        id.to_owned(),
                        response,
                        lead_len,
                        lead_end + 1,
                        end,
                    ),
                    status,
                    content_length: end - start + 1,
                    content_range,
                    content_type,
                });
            }
            let upstream_method = if matches!(sanitized, Some(SanitizedRange::Unsatisfiable)) {
                Method::HEAD
            } else {
                method.clone()
            };
            let upstream_range = match sanitized {
                Some(plan) => sanitized_range_header(plan),
                None => range.map(str::to_owned),
            };
            let response = self
                .send_media_request(upstream_method, url.clone(), upstream_range.as_deref())
                .await?;
            let invalid_range =
                sanitized.is_some_and(|plan| !matches_sanitized_range(&response, plan));
            if attempt == 0 && (invalid_range || is_stale_media_status(response.status())) {
                drop(response);
                self.invalidate_download_url_if_matches(id, &url).await;
                url = self.resolve_download_url(id, false).await?;
                continue;
            }
            if invalid_range {
                return Err(QuarkCloudError::Unavailable);
            }
            return Ok(match sanitized {
                Some(plan) if method == Method::GET && plan != SanitizedRange::Unsatisfiable => {
                    let content_type = response
                        .headers()
                        .get(CONTENT_TYPE)
                        .and_then(|value| value.to_str().ok())
                        .map(str::to_owned)
                        .or_else(|| video_content_type(&entry.item.file_name));
                    let (start, end, status, content_range) = stream_metadata(plan, playable_size);
                    let content_length = end - start + 1;
                    CloudContentResponse::Streamed {
                        stream: Box::pin(bounded_media_stream(response, content_length)),
                        status,
                        content_length,
                        content_range,
                        content_type,
                    }
                }
                Some(plan) => {
                    let (response, status_override) =
                        rewrite_sanitized_response(response, plan, playable_size);
                    CloudContentResponse::Upstream {
                        response,
                        status_override,
                    }
                }
                None => CloudContentResponse::Upstream {
                    response,
                    status_override: None,
                },
            });
        }
        Err(QuarkCloudError::Unavailable)
    }

    #[cfg(test)]
    fn parallel_content_response(
        &self,
        id: &str,
        range: SanitizedRange,
        total_size: u64,
        content_type: Option<String>,
    ) -> CloudContentResponse {
        let (start, end, status, content_range) = stream_metadata(range, total_size);
        CloudContentResponse::Streamed {
            stream: self.parallel_chunks_stream(id.to_owned(), start, end),
            status,
            content_length: end - start + 1,
            content_range,
            content_type,
        }
    }

    fn parallel_chunks_stream(
        &self,
        id: String,
        start: u64,
        end: u64,
    ) -> Pin<Box<dyn futures_util::Stream<Item = io::Result<Bytes>> + Send>> {
        let chunks = split_byte_range(start, end, PARALLEL_STREAM_CHUNK_BYTES);
        let cloud = self.clone();
        let stream = stream::iter(chunks)
            .map(move |chunk| {
                let cloud = cloud.clone();
                let id = id.clone();
                async move {
                    let permit = cloud
                        .inner
                        .chunk_semaphore
                        .clone()
                        .acquire_owned()
                        .await
                        .map_err(io::Error::other)?;
                    let bytes = cloud.fetch_parallel_chunk(&id, chunk).await?;
                    Ok((bytes, permit))
                }
            })
            .buffered(PARALLEL_STREAM_CONCURRENCY)
            // 排队等待按序交付的分片也占用全局预算。
            .map(|result: io::Result<_>| result.map(|(bytes, _permit)| bytes));
        Box::pin(stream)
    }

    /// 先零缓冲流式透传首段 256 KiB，客户端真正消费完首段后才惰性启动 3×4 MiB 并发预取：
    /// 既消除首字节等待 4 MiB 攒包的延迟，又避免尾部 `moov` 探测或 `preload=metadata`
    /// 提前取消时把 12 MiB 废弃数据灌爆隧道/带宽。
    fn lead_in_then_parallel_stream(
        &self,
        id: String,
        lead_response: Response,
        lead_len: u64,
        tail_start: u64,
        tail_end: u64,
    ) -> Pin<Box<dyn futures_util::Stream<Item = io::Result<Bytes>> + Send + 'static>> {
        type ByteStream = Pin<Box<dyn futures_util::Stream<Item = io::Result<Bytes>> + Send>>;
        enum Phase {
            Lead {
                stream: ByteStream,
                tail: Option<(QuarkCloud, String, u64, u64)>,
            },
            Tail(ByteStream),
            Done,
        }
        let initial = Phase::Lead {
            stream: Box::pin(bounded_media_stream(lead_response, lead_len)),
            tail: (tail_start <= tail_end).then(|| (self.clone(), id, tail_start, tail_end)),
        };
        Box::pin(stream::unfold(initial, |mut phase| async move {
            loop {
                match &mut phase {
                    Phase::Lead { stream, tail } => match stream.next().await {
                        Some(Ok(bytes)) => return Some((Ok(bytes), phase)),
                        Some(Err(err)) => {
                            *tail = None;
                            return Some((Err(err), Phase::Done));
                        }
                        None => match tail.take() {
                            Some((cloud, id, start, end)) => {
                                phase = Phase::Tail(cloud.parallel_chunks_stream(id, start, end));
                            }
                            None => return None,
                        },
                    },
                    Phase::Tail(stream) => match stream.next().await {
                        Some(Ok(bytes)) => return Some((Ok(bytes), phase)),
                        Some(Err(err)) => return Some((Err(err), Phase::Done)),
                        None => return None,
                    },
                    Phase::Done => return None,
                }
            }
        }))
    }

    async fn fetch_parallel_chunk(&self, id: &str, range: ByteRange) -> io::Result<Bytes> {
        let header = format!("bytes={}-{}", range.start, range.end);
        for attempt in 0..PARALLEL_STREAM_ATTEMPTS {
            let is_last_attempt = attempt + 1 == PARALLEL_STREAM_ATTEMPTS;
            let url = match self.resolve_download_url(id, false).await {
                Ok(url) => url,
                Err(_) if !is_last_attempt => {
                    wait_before_parallel_retry(attempt).await;
                    continue;
                }
                Err(_) => return Err(parallel_stream_error()),
            };
            let response = match self
                .send_media_request(Method::GET, url.clone(), Some(&header))
                .await
            {
                Ok(response) => response,
                Err(_) if !is_last_attempt => {
                    self.invalidate_download_url_if_matches(id, &url).await;
                    wait_before_parallel_retry(attempt).await;
                    continue;
                }
                Err(_) => return Err(parallel_stream_error()),
            };
            if is_stale_media_status(response.status())
                || response.status().is_server_error()
                || response.status() == StatusCode::TOO_MANY_REQUESTS
            {
                self.invalidate_download_url_if_matches(id, &url).await;
                if !is_last_attempt {
                    wait_before_parallel_retry(attempt).await;
                    continue;
                }
            }
            if response.status() != StatusCode::PARTIAL_CONTENT
                || response_range(&response) != Some(range)
            {
                return Err(parallel_stream_error());
            }
            let expected_length = usize::try_from(range.end - range.start + 1)
                .map_err(|_| parallel_stream_error())?;
            if let Some(length) = response.content_length()
                && length != expected_length as u64
            {
                return Err(parallel_stream_error());
            }
            match read_exact_bounded_bytes(response, expected_length).await {
                Ok(bytes) => return Ok(Bytes::from(bytes)),
                Err(_) if !is_last_attempt => {
                    self.invalidate_download_url_if_matches(id, &url).await;
                    wait_before_parallel_retry(attempt).await;
                    continue;
                }
                Err(_) => return Err(parallel_stream_error()),
            }
        }
        Err(parallel_stream_error())
    }

    async fn resolve_playable_size(
        &self,
        entry: &QuarkMediaEntry,
        initial_url: Url,
    ) -> std::result::Result<(u64, Url), QuarkCloudError> {
        let source_size = u64::try_from(entry.item.size_bytes).unwrap_or_default();
        if entry.item.kind != CloudMediaKind::Video
            || extension(&entry.item.file_name).as_deref() != Some("mp4")
        {
            return Ok((source_size, initial_url));
        }
        if source_size == 0 {
            return Err(QuarkCloudError::Unavailable);
        }
        if source_size < 32 {
            return Ok((source_size, initial_url));
        }
        let mut flights = self.inner.in_flight_probes.lock().await;
        if let Some(cached) = self.inner.playable_sizes.lock().await.get(&entry.item.id)
            && cached.source_size == source_size
        {
            return Ok((cached.playable_size, initial_url));
        }

        let key = (entry.item.id.clone(), source_size);
        let flight = flights
            .entry(key.clone())
            .or_insert_with(|| {
                let (sender, receiver) = watch::channel(None);
                let cloud = self.clone();
                tokio::spawn(async move {
                    let mut result = cloud
                        .probe_playable_size(&key.0, source_size, initial_url)
                        .await;
                    let mut flights = cloud.inner.in_flight_probes.lock().await;
                    if let Ok((playable_size, url)) = &mut result {
                        // 旧链接仍可探测成功，发布前同步并发强刷已取得的新直链。
                        if let Some(latest) = cloud.inner.resolved_links.lock().await.get(&key.0)
                            && latest.url != *url
                        {
                            url.clone_from(&latest.url);
                        }
                        cloud.inner.playable_sizes.lock().await.insert(
                            key.0.clone(),
                            PlayableSizeCacheEntry {
                                source_size,
                                playable_size: *playable_size,
                            },
                        );
                    }
                    sender.send_replace(Some(result));
                    flights.remove(&key);
                });
                receiver
            })
            .clone();
        drop(flights);
        wait_for_flight(flight).await
    }

    async fn probe_playable_size(
        &self,
        id: &str,
        source_size: u64,
        mut url: Url,
    ) -> Result<(u64, Url), QuarkCloudError> {
        let mut refreshed = false;
        let mut hops = 0;
        let mut state = Mp4ProbeState::Prefix;
        let playable_size = loop {
            let (start, limit) = match state {
                Mp4ProbeState::Prefix => (0, MP4_PROBE_PREFIX_BYTES),
                Mp4ProbeState::ContinueAt { offset, .. } => {
                    if hops == MAX_MP4_BOX_HOPS || source_size - offset < 8 {
                        return Err(QuarkCloudError::Unavailable);
                    }
                    hops += 1;
                    (offset, 16)
                }
                Mp4ProbeState::CandidateEnd(end) => (end, MP4_TRAILING_PROBE_BYTES),
                Mp4ProbeState::ConfirmedNoTrailer => break source_size,
                Mp4ProbeState::Inconclusive => return Err(QuarkCloudError::Unavailable),
            };
            let probe_len = limit.min(source_size - start);
            let end = start + probe_len - 1;
            let range = format!("bytes={start}-{end}");
            let probe = self
                .send_media_request(Method::GET, url.clone(), Some(&range))
                .await?;
            if is_stale_media_status(probe.status()) {
                drop(probe);
                self.invalidate_download_url_if_matches(id, &url).await;
                if refreshed {
                    return Err(QuarkCloudError::Unavailable);
                }
                url = self.resolve_download_url(id, false).await?;
                refreshed = true;
                state = Mp4ProbeState::Prefix;
                continue;
            }
            if matches!(state, Mp4ProbeState::Prefix) {
                if probe.status() != StatusCode::OK && !covers_prefix(&probe, end) {
                    return Err(QuarkCloudError::Unavailable);
                }
                let bytes = read_prefix_bytes(probe, probe_len as usize)
                    .await
                    .map_err(|_| QuarkCloudError::Unavailable)?;
                if bytes.len() < probe_len as usize {
                    return Err(QuarkCloudError::Unavailable);
                }
                state = detect_mp4_media_end(&bytes, source_size, 0, false);
                continue;
            }
            if probe.status() != StatusCode::PARTIAL_CONTENT
                || response_content_range(&probe) != Some((ByteRange { start, end }, source_size))
            {
                return Err(QuarkCloudError::Unavailable);
            }
            let bytes = read_exact_bounded_bytes(probe, probe_len as usize)
                .await
                .map_err(|_| QuarkCloudError::Unavailable)?;
            if let Mp4ProbeState::ContinueAt { saw_moov, .. } = state {
                state = detect_mp4_media_end(&bytes, source_size, start, saw_moov);
            } else {
                break if is_huawei_debug_video_trailer(&bytes) {
                    start
                } else {
                    source_size
                };
            }
        };
        Ok((playable_size, url))
    }

    async fn send_media_request(
        &self,
        method: Method,
        url: Url,
        range: Option<&str>,
    ) -> std::result::Result<Response, QuarkCloudError> {
        self.send_media_request_with_headers(method, url, range, ConditionalHeaders::default())
            .await
    }

    async fn send_media_request_with_headers(
        &self,
        method: Method,
        url: Url,
        range: Option<&str>,
        conditional: ConditionalHeaders<'_>,
    ) -> Result<Response, QuarkCloudError> {
        validate_quark_url(&url)?;
        let cookie = self.inner.cookie_store.header().await;
        let mut request = self
            .inner
            .media_client
            .request(method, url)
            .header(COOKIE, cookie)
            .header(REFERER, REFERER_VALUE)
            .header(USER_AGENT, USER_AGENT_VALUE);
        if let Some(value) = conditional.if_none_match {
            request = request.header(IF_NONE_MATCH, value);
        }
        if let Some(value) = conditional.if_modified_since {
            request = request.header(IF_MODIFIED_SINCE, value);
        }
        if let Some(value) = range {
            request = request.header(RANGE, value);
        }
        let response = request
            .send()
            .await
            .map_err(|_| QuarkCloudError::Unavailable)?;
        self.inner
            .cookie_store
            .merge_response_headers(response.headers())
            .await
            .map_err(|_| QuarkCloudError::Unavailable)?;
        Ok(response)
    }

    async fn resolve_download_url(
        &self,
        id: &str,
        force_refresh: bool,
    ) -> std::result::Result<Url, QuarkCloudError> {
        let mut flights = self.inner.in_flight_links.lock().await;
        if !force_refresh {
            let cache = self.inner.resolved_links.lock().await;
            if let Some(entry) = cache.get(id)
                && entry.loaded_at.elapsed() < self.inner.link_cache_ttl
            {
                return Ok(entry.url.clone());
            }
        }
        // 在途任务一律实际请求上游，强刷只可合并在途请求，不能读取旧缓存。
        let flight = if let Some(flight) = flights.get(id) {
            flight.clone()
        } else {
            let (sender, receiver) = watch::channel(None);
            let cloud = self.clone();
            let id = id.to_owned();
            flights.insert(id.clone(), receiver.clone());
            tokio::spawn(async move {
                let result = cloud.fetch_download_url(&id).await;
                let mut flights = cloud.inner.in_flight_links.lock().await;
                let ttl = cloud.inner.link_cache_ttl;
                if let Ok(url) = &result
                    && !ttl.is_zero()
                {
                    let mut cache = cloud.inner.resolved_links.lock().await;
                    cache.retain(|_, entry| entry.loaded_at.elapsed() < ttl);
                    cache.insert(
                        id.clone(),
                        ResolvedLinkCacheEntry {
                            url: url.clone(),
                            loaded_at: Instant::now(),
                        },
                    );
                }
                sender.send_replace(Some(result));
                flights.remove(&id);
            });
            receiver
        };
        drop(flights);
        wait_for_flight(flight).await
    }

    async fn invalidate_download_url_if_matches(&self, id: &str, failed_url: &Url) {
        let mut cache = self.inner.resolved_links.lock().await;
        if cache.get(id).is_some_and(|entry| entry.url == *failed_url) {
            cache.remove(id);
        }
    }

    async fn fetch_download_url(&self, id: &str) -> Result<Url, QuarkCloudError> {
        let data: Vec<DownloadInfo> = self
            .send_api(
                Method::POST,
                "file/download",
                &[("pr", "ucpro"), ("fr", "pc"), ("uc_param_str", "")],
                Some(json!({ "fids": [id] })),
            )
            .await?;
        let source = data
            .into_iter()
            .next()
            .filter(|item| !item.download_url.is_empty())
            .ok_or(QuarkCloudError::NotFound)?;
        let url = Url::parse(&source.download_url).map_err(|_| QuarkCloudError::Unavailable)?;
        validate_quark_url(&url)?;
        Ok(url)
    }

    async fn find_entry(&self, id: &str) -> Result<(QuarkMediaEntry, u64), QuarkCloudError> {
        let observed = self.cached_catalog().await;
        if let Some(snapshot) = &observed {
            if let Some(entry) = snapshot.get(id) {
                return Ok((entry.clone(), snapshot.revision));
            }
            if self
                .inner
                .missing_ids
                .lock()
                .await
                .get(id)
                .is_some_and(|&(revision, expires)| {
                    revision == snapshot.revision && Instant::now() < expires
                })
            {
                return Err(QuarkCloudError::NotFound);
            }
        }
        let snapshot = self.refresh_catalog(observed.map(|s| s.revision)).await?;
        if let Some(entry) = snapshot.get(id) {
            return Ok((entry.clone(), snapshot.revision));
        }
        self.remember_missing_id(id, snapshot.revision).await;
        Err(QuarkCloudError::NotFound)
    }

    async fn remember_missing_id(&self, id: &str, revision: u64) {
        // 与发布保持相同锁序，使代次核对和写入不可被新目录打断。
        let catalog = self.inner.catalog.lock().await;
        if catalog.as_ref().is_some_and(|s| s.revision == revision) {
            let mut missing = self.inner.missing_ids.lock().await;
            let now = Instant::now();
            missing.retain(|_, (_, expires)| *expires > now);
            missing.insert(id.to_owned(), (revision, now + MISSING_ID_TTL));
        }
    }

    async fn load_catalog(&self) -> Result<Arc<CatalogSnapshot>, QuarkCloudError> {
        if let Some(snapshot) = self.cached_catalog().await {
            return Ok(snapshot);
        }
        self.refresh_catalog(None).await
    }

    async fn cached_catalog(&self) -> Option<Arc<CatalogSnapshot>> {
        self.inner
            .catalog
            .lock()
            .await
            .as_ref()
            .filter(|s| s.loaded_at.elapsed() < self.inner.cache_ttl)
            .map(Arc::clone)
    }

    async fn refresh_catalog(
        &self,
        observed_revision: Option<u64>,
    ) -> Result<Arc<CatalogSnapshot>, QuarkCloudError> {
        let mut active = self.inner.in_flight_catalog.lock().await;
        if let Some(snapshot) = self.inner.catalog.lock().await.as_ref()
            && match observed_revision {
                Some(revision) => snapshot.revision > revision,
                None => snapshot.loaded_at.elapsed() < self.inner.cache_ttl,
            }
        {
            return Ok(Arc::clone(snapshot));
        }
        let flight = active
            .get_or_insert_with(|| {
                let (sender, receiver) = watch::channel(None);
                let cloud = self.clone();
                tokio::spawn(async move {
                    let entries = cloud.fetch_catalog().await;
                    let mut active = cloud.inner.in_flight_catalog.lock().await;
                    let result = match entries {
                        Ok(entries) => Ok(cloud.publish_catalog(entries).await),
                        Err(error) => Err(error),
                    };
                    sender.send_replace(Some(result));
                    *active = None;
                });
                receiver
            })
            .clone();
        drop(active);
        wait_for_flight(flight).await
    }

    async fn publish_catalog(&self, entries: Vec<QuarkMediaEntry>) -> Arc<CatalogSnapshot> {
        // 同一文件可能在两次扫描之间跨根移动。先保留最后一次归属，再派生所有列表。
        let mut unique = HashMap::with_capacity(entries.len());
        for entry in entries {
            unique.insert(entry.item.id.clone(), entry);
        }
        let mut entries: Vec<_> = unique
            .into_values()
            .filter(|e| e.scope == QuarkCatalogScope::Cloud || e.item.kind == CloudMediaKind::Video)
            .collect();
        sort_quark_entries(&mut entries);
        let index_by_id = entries
            .iter()
            .enumerate()
            .map(|(index, entry)| (entry.item.id.clone(), index))
            .collect::<HashMap<_, _>>();
        let mut videos = Vec::new();
        let mut photos = Vec::new();
        let mut early_learning_videos = Vec::new();
        for entry in &entries {
            if entry.scope == QuarkCatalogScope::EarlyLearning {
                early_learning_videos.push(entry.early_learning_video());
                continue;
            }
            let item = &entry.item;
            let list = match item.kind {
                CloudMediaKind::Video => &mut videos,
                CloudMediaKind::Photo => &mut photos,
            };
            list.push(PreparedCloudMediaEntry {
                display_name: cloud_filename::display_name(item.kind, &item.file_name),
                item: item.clone(),
            });
        }
        for list in [&mut videos, &mut photos] {
            list.sort_by_cached_key(|e| {
                std::cmp::Reverse((e.display_name.to_lowercase(), e.display_name.clone()))
            });
        }
        early_learning_videos.sort_by(|a, b| {
            natord::compare_ignore_case(&a.folder_path, &b.folder_path)
                .then_with(|| a.folder_path.cmp(&b.folder_path))
                .then_with(|| natord::compare_ignore_case(&a.item.file_name, &b.item.file_name))
                .then_with(|| a.item.file_name.cmp(&b.item.file_name))
                .then_with(|| a.item.id.cmp(&b.item.id))
        });
        let mut catalog = self.inner.catalog.lock().await;
        let generation = catalog.as_ref().map_or(1, |old| {
            let unchanged = old.entries.len() == entries.len()
                && entries.iter().all(|e| {
                    old.get(&e.item.id).is_some_and(|prev| {
                        prev.scope == e.scope
                            && prev.folder_path == e.folder_path
                            && prev.item == e.item
                    })
                });
            old.generation + u64::from(!unchanged)
        });
        let snapshot = Arc::new(CatalogSnapshot {
            generation,
            videos,
            photos,
            early_learning_videos,
            revision: catalog.as_ref().map_or(1, |s| s.revision + 1),
            loaded_at: Instant::now(),
            entries,
            index_by_id,
        });
        self.inner.missing_ids.lock().await.clear();
        *catalog = Some(Arc::clone(&snapshot));
        snapshot
    }

    async fn fetch_catalog(&self) -> std::result::Result<Vec<QuarkMediaEntry>, QuarkCloudError> {
        self.check_account().await?;
        let root = self.resolve_root(self.root_path()).await?;
        let early = self.resolve_root(self.early_learning_path()).await?;
        if root == early {
            return Err(if root.is_none() {
                QuarkCloudError::RootNotFound
            } else {
                QuarkCloudError::Unavailable
            });
        }
        let mut entries = Vec::new();
        if let Some(fid) = root {
            self.scan_root(fid, QuarkCatalogScope::Cloud, &mut entries)
                .await?;
        }
        if let Some(fid) = early {
            self.scan_root(fid, QuarkCatalogScope::EarlyLearning, &mut entries)
                .await?;
        }
        Ok(entries)
    }

    async fn resolve_root(&self, path: &str) -> Result<Option<String>, QuarkCloudError> {
        let paths: Vec<Option<PathInfo>> = self
            .send_api(
                Method::POST,
                PATH_LIST,
                &[("pr", "ucpro"), ("fr", "pc")],
                Some(json!({
                    "file_path": [path],
                    "namespace": "0"
                })),
            )
            .await?;
        if paths.len() > 1 {
            tracing::warn!("夸克目录查询 {path} 返回异常多项结果，拒绝降级为空目录");
            return Err(QuarkCloudError::Unavailable);
        }
        let fid = paths
            .into_iter()
            .next()
            .flatten()
            .and_then(|p| p.fid)
            .filter(|id| !id.trim().is_empty());
        if fid.is_none() {
            tracing::warn!("夸克网盘目录 {path} 未找到，将此分类视为空");
        }
        Ok(fid)
    }

    async fn scan_root(
        &self,
        root_fid: String,
        scope: QuarkCatalogScope,
        entries: &mut Vec<QuarkMediaEntry>,
    ) -> Result<(), QuarkCloudError> {
        let mut directories = VecDeque::from([(root_fid, String::new())]);
        let mut visited = HashSet::new();
        while let Some((directory, folder_path)) = directories.pop_front() {
            if !visited.insert(directory.clone()) {
                continue;
            }
            if visited.len() > MAX_RECURSIVE_DIRECTORIES {
                return Err(QuarkCloudError::Unavailable);
            }
            let mut page = 1usize;
            loop {
                let page_value = page.to_string();
                let size_value = PAGE_SIZE.to_string();
                let data: ListData = self
                    .send_api(
                        Method::GET,
                        "file/sort",
                        &[
                            ("pr", "ucpro"),
                            ("fr", "pc"),
                            ("uc_param_str", ""),
                            ("pdir_fid", directory.as_str()),
                            ("_page", page_value.as_str()),
                            ("_size", size_value.as_str()),
                            ("_fetch_total", "1"),
                            ("_fetch_sub_dirs", "0"),
                            ("fetch_all_file", "1"),
                        ],
                        None,
                    )
                    .await?;
                let count = data.list.len();
                for item in data.list {
                    if item.is_directory() {
                        if !item.fid.is_empty() {
                            let path = match scope {
                                QuarkCatalogScope::Cloud => String::new(),
                                QuarkCatalogScope::EarlyLearning if folder_path.is_empty() => {
                                    item.file_name
                                }
                                QuarkCatalogScope::EarlyLearning => {
                                    format!("{folder_path}/{}", item.file_name)
                                }
                            };
                            directories.push_back((item.fid, path));
                        }
                    } else if let Some(entry) = item.into_media_entry(scope, &folder_path) {
                        entries.push(entry);
                    }
                }
                if count < PAGE_SIZE {
                    break;
                }
                page = page.checked_add(1).ok_or(QuarkCloudError::Unavailable)?;
            }
        }
        Ok(())
    }

    async fn check_account(&self) -> std::result::Result<(), QuarkCloudError> {
        let data: AccountData = self
            .send_json_url(
                Method::GET,
                self.inner.account_info_url.clone(),
                &[("fr", "pc"), ("platform", "pc")],
                None,
                true,
            )
            .await?;
        if data.nickname.is_empty() {
            return Err(QuarkCloudError::Unauthorized);
        }
        Ok(())
    }

    async fn send_api<T: DeserializeOwned>(
        &self,
        method: Method,
        relative_path: &str,
        query: &[(&str, &str)],
        body: Option<Value>,
    ) -> std::result::Result<T, QuarkCloudError> {
        let url = self
            .inner
            .api_base_url
            .join(relative_path)
            .map_err(|_| QuarkCloudError::Unavailable)?;
        self.send_json_url(method, url, query, body, relative_path != PATH_LIST)
            .await
    }

    async fn send_json_url<T: DeserializeOwned>(
        &self,
        method: Method,
        url: Url,
        query: &[(&str, &str)],
        body: Option<Value>,
        retry_auth: bool,
    ) -> std::result::Result<T, QuarkCloudError> {
        validate_quark_url(&url)?;
        let _request_guard = self.inner.api_request_lock.lock().await;
        let mut last_error = QuarkCloudError::Unavailable;
        for attempt in 0..2 {
            let cookie = self.inner.cookie_store.header().await;
            let mut request = self
                .inner
                .api_client
                .request(method.clone(), url.clone())
                .query(query)
                .header(COOKIE, cookie)
                .header(REFERER, REFERER_VALUE)
                .header(USER_AGENT, USER_AGENT_VALUE);
            if let Some(payload) = body.as_ref() {
                request = request.json(payload);
            }
            let response = request
                .send()
                .await
                .map_err(|_| QuarkCloudError::Unavailable)?;
            let status = response.status();
            let headers = response.headers().clone();
            let bytes = response
                .bytes()
                .await
                .map_err(|_| QuarkCloudError::Unavailable)?;
            let cookie_changed = self
                .inner
                .cookie_store
                .merge_response_headers(&headers)
                .await
                .map_err(|_| QuarkCloudError::Unavailable)?;
            let decoded = serde_json::from_slice::<ApiEnvelope<T>>(&bytes);
            match decoded {
                Ok(envelope) if status.is_success() && api_code_is_success(&envelope.code) => {
                    return envelope.data.ok_or(QuarkCloudError::Unavailable);
                }
                Ok(envelope) => {
                    last_error = classify_api_error(
                        status,
                        api_code_number(&envelope.code),
                        &envelope.message,
                    );
                }
                Err(_) => {
                    last_error = classify_api_error(status, -1, "");
                }
            }
            if retry_auth
                && attempt == 0
                && (cookie_changed
                    || is_retryable_auth_status(status)
                    || last_error == QuarkCloudError::Unauthorized)
            {
                continue;
            }
            break;
        }
        Err(last_error)
    }
}

impl CookieStore {
    async fn load(path: PathBuf) -> Result<Self> {
        let raw = tokio::fs::read_to_string(&path).await.with_context(|| {
            format!(
                "夸克 Cookie 文件不存在，请先粘贴完整 Cookie：{}",
                path.display()
            )
        })?;
        Ok(Self::new(path, parse_cookie_header(&raw)?))
    }

    fn new(path: PathBuf, values: BTreeMap<String, String>) -> Self {
        Self {
            inner: Arc::new(CookieStoreInner {
                path,
                values: Mutex::new(values),
                version: AtomicU64::new(0),
                persisted_version: AtomicU64::new(0),
                persist_lock: Mutex::new(()),
                temp_seq: AtomicU64::new(0),
            }),
        }
    }

    async fn header(&self) -> String {
        let values = self.inner.values.lock().await;
        serialize_cookie_header(&values)
    }

    async fn value(&self, name: &str) -> Option<String> {
        self.inner.values.lock().await.get(name).cloned()
    }

    async fn merge_response_headers(&self, headers: &HeaderMap) -> Result<bool> {
        let updates = headers
            .get_all(SET_COOKIE)
            .iter()
            .filter_map(|value| value.to_str().ok())
            .filter_map(parse_set_cookie)
            .collect::<Vec<_>>();
        let mut values = self.inner.values.lock().await;
        let mut changed = false;
        for update in updates {
            if update.remove {
                changed |= values.remove(&update.name).is_some();
            } else if values.get(&update.name) != Some(&update.value) {
                values.insert(update.name, update.value);
                changed = true;
            }
        }
        if changed {
            self.inner.version.fetch_add(1, Ordering::AcqRel);
        }
        let pending = self.inner.persisted_version.load(Ordering::Acquire)
            < self.inner.version.load(Ordering::Acquire);
        drop(values);
        if pending {
            // 调用方取消等待时，独立任务仍持有写锁直至原子替换完成。
            self.spawn_persist_task()
                .await
                .context("夸克 Cookie 持久化任务异常退出")??;
        }
        Ok(changed)
    }

    fn spawn_persist_task(&self) -> tokio::task::JoinHandle<Result<()>> {
        let inner = self.inner.clone();
        tokio::spawn(async move {
            let _guard = inner.persist_lock.lock().await;
            loop {
                let (target_ver, serialized) = {
                    let values = inner.values.lock().await;
                    let version = inner.version.load(Ordering::Acquire);
                    if version <= inner.persisted_version.load(Ordering::Acquire) {
                        return Ok(());
                    }
                    (version, serialize_cookie_header(&values))
                };
                let path = inner.path.clone();
                let seq = inner.temp_seq.fetch_add(1, Ordering::Relaxed);
                tokio::task::spawn_blocking(move || {
                    persist_cookie_file_atomic(&path, &serialized, target_ver, seq)
                })
                .await
                .context("夸克 Cookie 写入任务异常退出")??;
                inner.persisted_version.store(target_ver, Ordering::Release);
            }
        })
    }
}

struct CookieUpdate {
    name: String,
    value: String,
    remove: bool,
}

impl ListEntry {
    fn is_directory(&self) -> bool {
        self.dir || (self.file_type == 0 && self.obj_category.is_empty())
    }

    fn into_media_entry(
        self,
        scope: QuarkCatalogScope,
        folder_path: &str,
    ) -> Option<QuarkMediaEntry> {
        let kind = media_kind(&self)?;
        let thumbnail_source = [
            self.big_thumbnail.as_str(),
            self.thumbnail.as_str(),
            self.preview_url.as_str(),
        ]
        .into_iter()
        .find(|value| !value.is_empty())
        .and_then(|value| Url::parse(value).ok())
        .filter(|url| validate_quark_url(url).is_ok());
        if self.fid.is_empty() || self.file_name.is_empty() {
            return None;
        }
        Some(QuarkMediaEntry {
            scope,
            folder_path: folder_path.to_owned(),
            item: CloudMediaItem {
                id: self.fid,
                file_name: self.file_name,
                size_bytes: self.size,
                modified_at: normalize_timestamp(self.updated_at),
                kind,
            },
            thumbnail_source,
        })
    }
}

fn is_video_extension(ext: &str) -> bool {
    matches!(
        ext,
        "mp4"
            | "m4v"
            | "mov"
            | "mkv"
            | "webm"
            | "avi"
            | "wmv"
            | "flv"
            | "mpeg"
            | "mpg"
            | "3gp"
            | "ts"
    )
}

fn media_kind(entry: &ListEntry) -> Option<CloudMediaKind> {
    match entry.obj_category.to_ascii_lowercase().as_str() {
        "video" => Some(CloudMediaKind::Video),
        "image" | "photo" => Some(CloudMediaKind::Photo),
        _ => match extension(&entry.file_name).as_deref() {
            Some("mp4" | "m4v" | "mov" | "mkv" | "webm") => Some(CloudMediaKind::Video),
            Some("jpg" | "jpeg" | "png" | "webp" | "gif" | "heic" | "heif") => {
                Some(CloudMediaKind::Photo)
            }
            _ if entry.format_type.starts_with("video/") => Some(CloudMediaKind::Video),
            _ if entry.format_type.starts_with("image/") => Some(CloudMediaKind::Photo),
            _ => None,
        },
    }
}

fn extension(file_name: &str) -> Option<String> {
    file_name
        .rsplit_once('.')
        .map(|(_, extension)| extension.to_ascii_lowercase())
}

fn normalize_timestamp(value: i64) -> i64 {
    if value > 10_000_000_000 {
        value / 1_000
    } else {
        value
    }
}

fn deserialize_string_or_default<'de, D>(deserializer: D) -> std::result::Result<String, D::Error>
where
    D: Deserializer<'de>,
{
    Ok(Option::<String>::deserialize(deserializer)?.unwrap_or_default())
}

fn sort_quark_entries(entries: &mut [QuarkMediaEntry]) {
    entries.sort_by(|left, right| {
        natord::compare(&right.item.file_name, &left.item.file_name)
            .then_with(|| left.item.id.cmp(&right.item.id))
    });
}

fn api_code_is_success(code: &Value) -> bool {
    code.as_i64() == Some(0)
        || code
            .as_str()
            .is_some_and(|value| value == "0" || value.eq_ignore_ascii_case("ok"))
}

fn api_code_number(code: &Value) -> i64 {
    code.as_i64()
        .or_else(|| code.as_str()?.parse().ok())
        .unwrap_or(-1)
}

fn classify_api_error(status: StatusCode, code: i64, message: &str) -> QuarkCloudError {
    let normalized = message.to_ascii_lowercase();
    if is_retryable_auth_status(status)
        || normalized.contains("login")
        || normalized.contains("guest")
        || normalized.contains("unauthorized")
        || normalized.contains("st invalid")
    {
        QuarkCloudError::Unauthorized
    } else if status == StatusCode::TOO_MANY_REQUESTS
        || normalized.contains("too many")
        || normalized.contains("frequency")
        || code == 429
    {
        QuarkCloudError::RateLimited
    } else {
        QuarkCloudError::Unavailable
    }
}

fn is_retryable_auth_status(status: StatusCode) -> bool {
    matches!(
        status,
        StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN | StatusCode::PRECONDITION_FAILED
    )
}

fn is_stale_media_status(status: StatusCode) -> bool {
    is_retryable_auth_status(status)
}

fn validate_quark_url(url: &Url) -> std::result::Result<(), QuarkCloudError> {
    let Some(host) = url.host_str() else {
        return Err(QuarkCloudError::Unavailable);
    };
    #[cfg(test)]
    if url.scheme() == "http" && matches!(host, "127.0.0.1" | "localhost") {
        return Ok(());
    }
    if url.scheme() != "https" || !(host == "quark.cn" || host.ends_with(".quark.cn")) {
        return Err(QuarkCloudError::Unavailable);
    }
    Ok(())
}

#[derive(Debug, Eq, PartialEq)]
enum Mp4ProbeState {
    Prefix,
    ContinueAt { offset: u64, saw_moov: bool },
    CandidateEnd(u64),
    ConfirmedNoTrailer,
    Inconclusive,
}

fn detect_mp4_media_end(
    mut probe: &[u8],
    source_size: u64,
    mut offset: u64,
    mut saw_moov: bool,
) -> Mp4ProbeState {
    use Mp4ProbeState::*;

    if offset == 0 && probe.get(4..8) != Some(b"ftyp") {
        return ConfirmedNoTrailer;
    }
    loop {
        let remaining = source_size - offset;
        if remaining < 8 {
            return Inconclusive;
        }
        // 普通头或扩展头跨越探测窗口时，从该头的起点重新读取。
        if probe.len() < 8 {
            return ContinueAt { offset, saw_moov };
        }
        let atom_type = &probe[4..8];
        let (atom_size, header_size) = match u32::from_be_bytes(probe[..4].try_into().unwrap()) {
            0 => (remaining, 8),
            1 if remaining < 16 => return Inconclusive,
            1 if probe.len() < 16 => return ContinueAt { offset, saw_moov },
            1 => (u64::from_be_bytes(probe[8..16].try_into().unwrap()), 16),
            size => (u64::from(size), 8),
        };
        if atom_size < header_size || atom_size > remaining {
            return Inconclusive;
        }
        let next = offset + atom_size;
        if next == source_size {
            return ConfirmedNoTrailer;
        }
        saw_moov |= atom_type == b"moov";
        if atom_type == b"mdat" && saw_moov {
            return CandidateEnd(next);
        }
        if atom_size > probe.len() as u64 {
            return ContinueAt {
                offset: next,
                saw_moov,
            };
        }
        probe = &probe[atom_size as usize..];
        offset = next;
    }
}

fn is_huawei_debug_video_trailer(bytes: &[u8]) -> bool {
    bytes.starts_with(b"model")
        && bytes
            .windows(b"debugVideoInfo".len())
            .any(|window| window == b"debugVideoInfo")
}

fn sanitize_range(range: Option<&str>, playable_size: u64) -> SanitizedRange {
    let Some(raw) = range.map(str::trim) else {
        return SanitizedRange::Full {
            start: 0,
            end: playable_size - 1,
        };
    };
    let Some((unit, value)) = raw.split_once('=') else {
        return SanitizedRange::Unsatisfiable;
    };
    if !unit.eq_ignore_ascii_case("bytes") || value.contains(',') {
        return SanitizedRange::Unsatisfiable;
    }
    let Some((start, end)) = value.split_once('-') else {
        return SanitizedRange::Unsatisfiable;
    };
    if start.is_empty() {
        let Ok(suffix) = end.parse::<u64>() else {
            return SanitizedRange::Unsatisfiable;
        };
        if suffix == 0 {
            return SanitizedRange::Unsatisfiable;
        }
        return SanitizedRange::Partial {
            start: playable_size.saturating_sub(suffix),
            end: playable_size - 1,
        };
    }
    let Ok(start) = start.parse::<u64>() else {
        return SanitizedRange::Unsatisfiable;
    };
    if start >= playable_size {
        return SanitizedRange::Unsatisfiable;
    }
    let end = if end.is_empty() {
        playable_size - 1
    } else {
        let Ok(end) = end.parse::<u64>() else {
            return SanitizedRange::Unsatisfiable;
        };
        end.min(playable_size - 1)
    };
    if end < start {
        return SanitizedRange::Unsatisfiable;
    }
    SanitizedRange::Partial { start, end }
}

fn sanitized_range_header(range: SanitizedRange) -> Option<String> {
    match range {
        SanitizedRange::Full { start, end } | SanitizedRange::Partial { start, end } => {
            Some(format!("bytes={start}-{end}"))
        }
        SanitizedRange::Unsatisfiable => None,
    }
}

fn stream_range_length(range: SanitizedRange) -> u64 {
    match range {
        SanitizedRange::Full { start, end } | SanitizedRange::Partial { start, end } => {
            end.saturating_sub(start).saturating_add(1)
        }
        SanitizedRange::Unsatisfiable => 0,
    }
}

fn split_byte_range(start: u64, end: u64, chunk_size: u64) -> Vec<ByteRange> {
    if chunk_size == 0 || start > end {
        return Vec::new();
    }
    let mut chunks = Vec::new();
    let mut cursor = start;
    loop {
        let chunk_end = cursor.saturating_add(chunk_size - 1).min(end);
        chunks.push(ByteRange {
            start: cursor,
            end: chunk_end,
        });
        if chunk_end == end {
            break;
        }
        cursor = chunk_end + 1;
    }
    chunks
}

fn parse_content_range(value: &str) -> Option<(ByteRange, u64)> {
    let raw = value.trim().strip_prefix("bytes ")?;
    let (range, total) = raw.split_once('/')?;
    let (start, end) = range.split_once('-')?;
    let start = start.parse::<u64>().ok()?;
    let end = end.parse::<u64>().ok()?;
    let total = total.parse::<u64>().ok()?;
    (start <= end && end < total).then_some((ByteRange { start, end }, total))
}

fn response_content_range(response: &Response) -> Option<(ByteRange, u64)> {
    let header = response.headers().get(CONTENT_RANGE)?.to_str().ok()?;
    parse_content_range(header)
}

fn response_range(response: &Response) -> Option<ByteRange> {
    response_content_range(response).map(|(range, _)| range)
}

fn covers_prefix(response: &Response, end: u64) -> bool {
    response.status() == StatusCode::PARTIAL_CONTENT
        && response_range(response).is_some_and(|range| range.start == 0 && range.end >= end)
}

fn matches_sanitized_range(response: &Response, plan: SanitizedRange) -> bool {
    match plan {
        SanitizedRange::Unsatisfiable => true,
        SanitizedRange::Full { end, .. } | SanitizedRange::Partial { start: 0, end } => {
            covers_prefix(response, end)
                || (response.status() == StatusCode::OK
                    && response
                        .headers()
                        .get(CONTENT_LENGTH)
                        .and_then(|value| value.to_str().ok()?.parse::<u64>().ok())
                        .is_some_and(|length| length > end))
        }
        SanitizedRange::Partial { start, end } => {
            response.status() == StatusCode::PARTIAL_CONTENT
                && response_range(response) == Some(ByteRange { start, end })
        }
    }
}

fn stream_metadata(
    range: SanitizedRange,
    total_size: u64,
) -> (u64, u64, StatusCode, Option<String>) {
    match range {
        SanitizedRange::Full { start, end } => (start, end, StatusCode::OK, None),
        SanitizedRange::Partial { start, end } => (
            start,
            end,
            StatusCode::PARTIAL_CONTENT,
            Some(format!("bytes {start}-{end}/{total_size}")),
        ),
        SanitizedRange::Unsatisfiable => unreachable!("无法满足的 Range 不会进入视频流"),
    }
}

async fn read_prefix_bytes(response: Response, max_bytes: usize) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::with_capacity(max_bytes);
    let mut stream = response.bytes_stream();
    while bytes.len() < max_bytes {
        let Some(chunk) = stream.next().await else {
            break;
        };
        let chunk = chunk.map_err(io::Error::other)?;
        bytes.extend_from_slice(&chunk[..chunk.len().min(max_bytes - bytes.len())]);
    }
    Ok(bytes)
}

async fn read_exact_bounded_bytes(response: Response, expected_len: usize) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::with_capacity(expected_len);
    let mut stream = response.bytes_stream();
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(io::Error::other)?;
        if chunk.len() > expected_len - bytes.len() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "夸克分片超过预期长度",
            ));
        }
        bytes.extend_from_slice(&chunk);
    }
    if bytes.len() != expected_len {
        return Err(io::ErrorKind::UnexpectedEof.into());
    }
    Ok(bytes)
}

fn bounded_media_stream(
    response: Response,
    length: u64,
) -> impl futures_util::Stream<Item = io::Result<Bytes>> {
    stream::try_unfold(Some((response, length)), |state| async move {
        let Some((mut response, remaining)) = state else {
            return Ok(None);
        };
        let chunk = response
            .chunk()
            .await
            .map_err(io::Error::other)?
            .ok_or(io::ErrorKind::UnexpectedEof)?;
        let count = remaining.min(chunk.len() as u64);
        let next = (count < remaining).then_some((response, remaining - count));
        Ok(Some((chunk.slice(..count as usize), next)))
    })
}

fn parallel_stream_error() -> io::Error {
    io::Error::other("夸克视频分片读取失败")
}

async fn wait_before_parallel_retry(attempt: usize) {
    tokio::time::sleep(Duration::from_millis(150 * (attempt as u64 + 1))).await;
}

fn video_content_type(file_name: &str) -> Option<String> {
    let value = match extension(file_name).as_deref()? {
        "mp4" | "m4v" => "video/mp4",
        "mov" => "video/quicktime",
        "mkv" => "video/x-matroska",
        "webm" => "video/webm",
        _ => return None,
    };
    Some(value.to_owned())
}

fn rewrite_sanitized_response(
    mut response: Response,
    range: SanitizedRange,
    playable_size: u64,
) -> (Response, Option<StatusCode>) {
    if !matches!(
        response.status(),
        StatusCode::OK | StatusCode::PARTIAL_CONTENT
    ) {
        return (response, None);
    }
    response
        .headers_mut()
        .insert(ACCEPT_RANGES, HeaderValue::from_static("bytes"));
    match range {
        SanitizedRange::Full { .. } => {
            response.headers_mut().remove(CONTENT_RANGE);
            response.headers_mut().insert(
                CONTENT_LENGTH,
                HeaderValue::from_str(&playable_size.to_string()).expect("视频长度应是有效响应头"),
            );
        }
        SanitizedRange::Partial { start, end } => {
            response.headers_mut().insert(
                CONTENT_LENGTH,
                HeaderValue::from_str(&(end - start + 1).to_string())
                    .expect("Range 长度应是有效响应头"),
            );
            response.headers_mut().insert(
                CONTENT_RANGE,
                HeaderValue::from_str(&format!("bytes {start}-{end}/{playable_size}"))
                    .expect("Content-Range 应是有效响应头"),
            );
        }
        SanitizedRange::Unsatisfiable => {
            response
                .headers_mut()
                .insert(CONTENT_LENGTH, HeaderValue::from_static("0"));
            response.headers_mut().insert(
                CONTENT_RANGE,
                HeaderValue::from_str(&format!("bytes */{playable_size}"))
                    .expect("416 Content-Range 应是有效响应头"),
            );
        }
    }
    let status_override = match range {
        SanitizedRange::Full { .. } => StatusCode::OK,
        SanitizedRange::Partial { .. } => StatusCode::PARTIAL_CONTENT,
        SanitizedRange::Unsatisfiable => StatusCode::RANGE_NOT_SATISFIABLE,
    };
    (response, Some(status_override))
}

fn parse_cookie_header(raw: &str) -> Result<BTreeMap<String, String>> {
    let trimmed = raw
        .trim_matches(['\r', '\n'])
        .strip_prefix('\u{feff}')
        .unwrap_or(raw.trim_matches(['\r', '\n']));
    if trimmed.contains(['\r', '\n']) {
        bail!("夸克 Cookie 必须完整放在同一行");
    }
    let values = trimmed
        .trim()
        .split(';')
        .filter_map(|part| {
            let (name, value) = part.trim().split_once('=')?;
            let name = name.trim();
            (!name.is_empty()).then(|| (name.to_owned(), value.trim().to_owned()))
        })
        .collect::<BTreeMap<_, _>>();
    if values.is_empty() {
        bail!("夸克 Cookie 文件为空或格式不正确");
    }
    reqwest::header::HeaderValue::from_str(&serialize_cookie_header(&values))
        .context("夸克 Cookie 包含非法请求头字符")?;
    Ok(values)
}

fn serialize_cookie_header(values: &BTreeMap<String, String>) -> String {
    values
        .iter()
        .map(|(name, value)| format!("{name}={value}"))
        .collect::<Vec<_>>()
        .join("; ")
}

fn parse_set_cookie(raw: &str) -> Option<CookieUpdate> {
    let mut segments = raw.split(';');
    let (name, value) = segments.next()?.trim().split_once('=')?;
    let name = name.trim();
    if name.is_empty() {
        return None;
    }
    let remove = value.is_empty()
        || segments.any(|segment| {
            segment
                .trim()
                .to_ascii_lowercase()
                .strip_prefix("max-age=")
                .is_some_and(|value| value.trim() == "0")
        });
    Some(CookieUpdate {
        name: name.to_owned(),
        value: value.trim().to_owned(),
        remove,
    })
}

fn persist_cookie_file_atomic(path: &Path, value: &str, version: u64, seq: u64) -> Result<()> {
    use std::io::Write;
    let tmp = path.with_file_name(format!(
        ".cookie.txt.tmp.{}.{version}.{seq}",
        std::process::id()
    ));
    let mut options = fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(&tmp).context("创建夸克 Cookie 临时文件失败")?;
    let result = (move || {
        file.write_all(value.as_bytes())?;
        file.sync_all()
    })()
    .and_then(|_| replace_cookie_file(&tmp, path));
    if result.is_err()
        && let Err(error) = fs::remove_file(&tmp)
    {
        tracing::warn!("清理夸克 Cookie 临时文件失败：{error}");
    }
    result.with_context(|| format!("无法持久化夸克 Cookie：{}", path.display()))
}

#[cfg(unix)]
fn replace_cookie_file(tmp: &Path, path: &Path) -> io::Result<()> {
    fs::rename(tmp, path)
}

#[cfg(windows)]
fn replace_cookie_file(tmp: &Path, path: &Path) -> io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn MoveFileExW(from: *const u16, to: *const u16, flags: u32) -> i32;
    }
    const MOVEFILE_REPLACE_EXISTING: u32 = 1;
    const MOVEFILE_WRITE_THROUGH: u32 = 8;
    let wide = |p: &Path| p.as_os_str().encode_wide().chain([0]).collect::<Vec<_>>();
    let from = wide(tmp);
    let to = wide(path);
    // SAFETY: 两个以零结尾的 UTF-16 路径在同步调用期间均保持有效。
    if unsafe {
        MoveFileExW(
            from.as_ptr(),
            to.as_ptr(),
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
        )
    } == 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn normalize_root_path(name: &str, value: &str) -> Result<String> {
    let value = value.trim();
    if !value.starts_with('/') || value.contains('\\') || value.chars().any(char::is_control) {
        bail!("{name} 必须是以 / 开头的网盘绝对路径");
    }
    let path = value.trim_end_matches('/');
    if path.is_empty() {
        return Ok("/".into());
    }
    if path[1..]
        .split('/')
        .any(|part| matches!(part.trim(), "" | "." | ".."))
    {
        bail!("{name} 包含非法路径段");
    }
    Ok(path.to_owned())
}

fn catalog_roots(root: String, early: String) -> Result<(String, String)> {
    let root = normalize_root_path("BOBO_QUARK_ROOT_PATH", &root)?;
    let early = normalize_root_path("BOBO_QUARK_EARLY_LEARNING_PATH", &early)?;
    let contains = |parent: &str, child: &str| {
        parent == "/"
            || child
                .strip_prefix(parent)
                .is_some_and(|rest| rest.is_empty() || rest.starts_with('/'))
    };
    if contains(&root, &early) || contains(&early, &root) {
        bail!("BOBO_QUARK_ROOT_PATH 与 BOBO_QUARK_EARLY_LEARNING_PATH 不能相同或互相包含");
    }
    Ok((root, early))
}

fn parse_bool_env(name: &str, default: bool) -> Result<bool> {
    match env::var(name) {
        Ok(value) => match value.trim().to_ascii_lowercase().as_str() {
            "1" | "true" | "yes" | "on" => Ok(true),
            "0" | "false" | "no" | "off" => Ok(false),
            _ => bail!("{name} 必须是 true 或 false"),
        },
        Err(env::VarError::NotPresent) => Ok(default),
        Err(error) => Err(error).with_context(|| format!("读取 {name} 失败")),
    }
}

fn parse_u64_env(name: &str, default: u64) -> Result<u64> {
    match env::var(name) {
        Ok(value) => value
            .parse::<u64>()
            .with_context(|| format!("{name} 必须是非负整数")),
        Err(env::VarError::NotPresent) => Ok(default),
        Err(error) => Err(error).with_context(|| format!("读取 {name} 失败")),
    }
}

#[cfg(test)]
mod tests {
    use std::{collections::HashMap, sync::Arc};

    use axum::{
        Json, Router,
        body::Body,
        extract::{Query, State},
        http::{HeaderMap as AxumHeaderMap, HeaderValue as AxumHeaderValue, StatusCode},
        response::Response as AxumResponse,
        routing::{get, post},
    };
    use futures_util::future::join_all;
    use reqwest::header::{CONTENT_RANGE, HeaderMap, HeaderValue, SET_COOKIE};
    use tempfile::tempdir;

    use super::*;

    #[derive(Clone)]
    struct MockQuarkState {
        base_url: String,
        catalog_requests: Arc<std::sync::Mutex<Vec<StatusCode>>>,
        catalog_status: Arc<std::sync::Mutex<StatusCode>>,
        path_requests: Arc<std::sync::Mutex<Vec<Value>>>,
        roots: Arc<std::sync::Mutex<HashMap<String, Value>>>,
        directories: Arc<std::sync::Mutex<HashMap<String, Value>>>,
        downloads: Arc<std::sync::Mutex<usize>>,
        media_headers: Arc<std::sync::Mutex<Vec<HeaderMap>>>,
        media_cookie: Arc<std::sync::Mutex<String>>,
        media_range: Arc<std::sync::Mutex<String>>,
        media_ranges: Arc<std::sync::Mutex<Vec<String>>>,
        stalled_range: Arc<std::sync::Mutex<Option<String>>>,
        responses: Arc<std::sync::Mutex<VecDeque<AxumResponse>>>,
    }

    #[test]
    fn 兼容账户接口字符串成功码与目录接口数字成功码() {
        let account: ApiEnvelope<AccountData> = serde_json::from_value(json!({
            "code": "OK",
            "data": {"nickname": "测试账号"}
        }))
        .unwrap();
        let listing: ApiEnvelope<ListData> = serde_json::from_value(json!({
            "code": 0,
            "data": {"list": []}
        }))
        .unwrap();

        assert!(api_code_is_success(&account.code));
        assert!(api_code_is_success(&listing.code));
        assert!(!api_code_is_success(&json!(429)));
        assert_eq!(api_code_number(&json!("429")), 429);
    }

    async fn mock_account(State(state): State<MockQuarkState>) -> AxumResponse {
        use axum::response::IntoResponse;
        let status = *state.catalog_status.lock().unwrap();
        state.catalog_requests.lock().unwrap().push(status);
        if !status.is_success() {
            return status.into_response();
        }
        (
            [(SET_COOKIE, "__puus=account-refreshed; Path=/; HttpOnly")],
            Json(json!({"code": 0, "data": {"nickname": "测试账号"}})),
        )
            .into_response()
    }

    async fn mock_path_list(
        State(state): State<MockQuarkState>,
        Json(body): Json<Value>,
    ) -> (StatusCode, Json<Value>) {
        state.path_requests.lock().unwrap().push(body.clone());
        let path = body["file_path"][0].as_str().unwrap();
        let root = state
            .roots
            .lock()
            .unwrap()
            .get(path)
            .cloned()
            .unwrap_or(Value::Null);
        if let Some(code) = root.as_u64() {
            return (
                StatusCode::from_u16(code as u16).unwrap(),
                Json(json!({"code":code})),
            );
        }
        (StatusCode::OK, Json(json!({"code": 0, "data": [root]})))
    }

    async fn mock_file_list(
        State(state): State<MockQuarkState>,
        Query(query): Query<HashMap<String, String>>,
    ) -> Json<Value> {
        let fid = &query["pdir_fid"];
        let list = if let Some(list) = state.directories.lock().unwrap().get(fid) {
            list.clone()
        } else if fid == "root" {
            json!([
                {"fid":"child","file_name":"课程","dir":true,"file_type":0},
                {"fid":"photo","file_name":"照片.png","dir":false,"file_type":1,"obj_category":"image","size":8,"updated_at":1700000000000_i64,"thumbnail":format!("{}/media/thumbnail", state.base_url)}
            ])
        } else {
            json!([
                {"fid":"video","file_name":"课程.mp4","dir":false,"file_type":1,"obj_category":"video","size":9 * 1024 * 1024,"updated_at":1700000000_i64,"thumbnail":format!("{}/media/thumbnail", state.base_url)}
            ])
        };
        Json(json!({"code": 0, "data": {"list": list}}))
    }

    async fn mock_download(
        State(state): State<MockQuarkState>,
    ) -> (
        [(reqwest::header::HeaderName, &'static str); 1],
        Json<Value>,
    ) {
        let mut downloads = state.downloads.lock().unwrap();
        *downloads += 1;
        (
            [(SET_COOKIE, "__puus=download-refreshed; Path=/; HttpOnly")],
            Json(json!({
                "code": 0,
                "data": [{"download_url": format!("{}/media/video?v={}", state.base_url, *downloads)}]
            })),
        )
    }

    async fn mock_media(
        State(state): State<MockQuarkState>,
        headers: AxumHeaderMap,
    ) -> AxumResponse {
        state.media_headers.lock().unwrap().push(headers.clone());
        *state.media_cookie.lock().unwrap() = headers
            .get(COOKIE)
            .and_then(|value| value.to_str().ok())
            .unwrap_or_default()
            .to_owned();
        let range = headers
            .get(RANGE)
            .and_then(|value| value.to_str().ok())
            .unwrap_or_default()
            .to_owned();
        *state.media_range.lock().unwrap() = range.clone();
        state.media_ranges.lock().unwrap().push(range.clone());
        if state.stalled_range.lock().unwrap().as_ref() == Some(&range) {
            return std::future::pending().await;
        }
        if let Some(response) = state.responses.lock().unwrap().pop_front() {
            return response;
        }
        let (start, end) = range
            .strip_prefix("bytes=")
            .and_then(|value| value.split_once('-'))
            .and_then(|(start, end)| Some((start.parse::<u64>().ok()?, end.parse::<u64>().ok()?)))
            .unwrap_or((0, 0));
        let body = (start..=end)
            .map(|offset| b'0' + u8::try_from(offset % 10).unwrap())
            .collect::<Vec<_>>();
        let mut response = AxumResponse::new(Body::from(body));
        *response.status_mut() = StatusCode::PARTIAL_CONTENT;
        response.headers_mut().insert(
            CONTENT_RANGE,
            AxumHeaderValue::from_str(&format!("bytes {start}-{end}/{}", 9 * 1024 * 1024)).unwrap(),
        );
        response
    }

    async fn start_mock_quark() -> (MockQuarkState, tokio::task::JoinHandle<()>) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base_url = format!("http://{}", listener.local_addr().unwrap());
        let state = MockQuarkState {
            base_url,
            catalog_requests: Arc::default(),
            catalog_status: Arc::default(),
            path_requests: Arc::default(),
            roots: Arc::new(std::sync::Mutex::new(HashMap::from([(
                "/菠萝乐园".into(),
                json!({"fid":"root"}),
            )]))),
            directories: Arc::default(),
            downloads: Arc::default(),
            media_headers: Arc::default(),
            media_cookie: Arc::new(std::sync::Mutex::new(String::new())),
            media_range: Arc::new(std::sync::Mutex::new(String::new())),
            media_ranges: Arc::new(std::sync::Mutex::new(Vec::new())),
            stalled_range: Arc::default(),
            responses: Arc::default(),
        };
        let app = Router::new()
            .route("/account/info", get(mock_account))
            .route("/1/clouddrive/file/info/path_list", post(mock_path_list))
            .route("/1/clouddrive/file/sort", get(mock_file_list))
            .route("/1/clouddrive/file/download", post(mock_download))
            .route("/media/video", get(mock_media))
            .route("/media/thumbnail", get(mock_media))
            .with_state(state.clone());
        let handle = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });
        (state, handle)
    }

    #[tokio::test]
    async fn 缩略图鉴权条件透传与上游失效重试() {
        use crate::api::tests::{assert_cloud_cache, test_app_with_cloud};
        use axum::http::{
            Request,
            header::{ETAG, LAST_MODIFIED},
        };
        use http_body_util::BodyExt;
        use tower::ServiceExt;
        let (mock, server) = start_mock_quark().await;
        let dir = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &dir.path().join("cookie.txt")).await;
        let (_root, app) =
            test_app_with_cloud(Some(crate::cloud::CloudSource::Quark(cloud.clone())));
        let uri = "/api/v1/cloud/media/photo/thumbnail";
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri(uri)
                    .header(IF_NONE_MATCH, "*")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
        assert!(mock.catalog_requests.lock().unwrap().is_empty());
        let tag = "\"picture\"";
        let date = "Wed, 21 Oct 2015 07:28:00 GMT";
        let request = |path: &str| {
            Request::builder()
                .uri(path)
                .header(
                    "authorization",
                    format!("Bearer {}", crate::auth::TEST_SESSION_TOKEN),
                )
                .header(IF_NONE_MATCH, tag)
                .header(IF_MODIFIED_SINCE, date)
                .body(Body::empty())
                .unwrap()
        };
        let upstream = |status| {
            AxumResponse::builder()
                .status(status)
                .header(ETAG, tag)
                .header(LAST_MODIFIED, date)
                .header(CONTENT_TYPE, "image/jpeg")
                .header(ACCEPT_RANGES, "bytes")
                .header(CONTENT_RANGE, "bytes 0-9/10")
                .body(Body::empty())
                .unwrap()
        };
        for stale in [
            StatusCode::UNAUTHORIZED,
            StatusCode::FORBIDDEN,
            StatusCode::PRECONDITION_FAILED,
        ] {
            for final_status in [StatusCode::NOT_MODIFIED, stale] {
                mock.responses
                    .lock()
                    .unwrap()
                    .extend([upstream(stale), upstream(final_status)]);
                let response = app.clone().oneshot(request(uri)).await.unwrap();
                let requests = std::mem::take(&mut *mock.media_headers.lock().unwrap());
                assert_eq!(requests.len(), 2);
                for headers in requests {
                    assert_eq!(headers[IF_NONE_MATCH], tag);
                    assert_eq!(headers[IF_MODIFIED_SINCE], date);
                }
                if final_status == StatusCode::NOT_MODIFIED {
                    assert_eq!(response.status(), StatusCode::NOT_MODIFIED);
                    assert_cloud_cache(&response, "private, max-age=3600");
                    assert_eq!(response.headers()[ETAG], tag);
                    assert_eq!(response.headers()[LAST_MODIFIED], date);
                    for name in [CONTENT_TYPE, CONTENT_LENGTH, CONTENT_RANGE, ACCEPT_RANGES] {
                        assert!(
                            !response.headers().contains_key(&name),
                            "{name}: {:?}",
                            response.headers()
                        );
                    }
                    assert!(
                        response
                            .into_body()
                            .collect()
                            .await
                            .unwrap()
                            .to_bytes()
                            .is_empty()
                    );
                } else {
                    assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
                    let body: Value = serde_json::from_slice(
                        &response.into_body().collect().await.unwrap().to_bytes(),
                    )
                    .unwrap();
                    assert_eq!(body["error"]["code"], "quark_unauthorized");
                }
            }
        }
        assert_eq!(mock.catalog_requests.lock().unwrap().len(), 7);
        let mut entries = cloud.load_catalog().await.unwrap().entries.clone();
        entries
            .iter_mut()
            .find(|e| e.item.id == "photo")
            .unwrap()
            .thumbnail_source = None;
        cloud.publish_catalog(entries).await;
        mock.responses
            .lock()
            .unwrap()
            .push_back(upstream(StatusCode::NOT_MODIFIED));
        let response = app.clone().oneshot(request(uri)).await.unwrap();
        assert_eq!(response.status(), StatusCode::NOT_MODIFIED);
        assert_eq!(*mock.downloads.lock().unwrap(), 1);
        let headers = mock.media_headers.lock().unwrap().pop().unwrap();
        assert_eq!(headers[IF_NONE_MATCH], tag);
        assert_eq!(headers[IF_MODIFIED_SINCE], date);
        let mut invalid = request(uri);
        invalid
            .headers_mut()
            .insert(IF_NONE_MATCH, HeaderValue::from_static("a\tb"));
        mock.responses
            .lock()
            .unwrap()
            .push_back(upstream(StatusCode::OK));
        let response = app.clone().oneshot(invalid).await.unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let headers = mock.media_headers.lock().unwrap().pop().unwrap();
        assert!(!headers.contains_key(IF_NONE_MATCH) && !headers.contains_key(IF_MODIFIED_SINCE));
        let content = app
            .oneshot(request("/api/v1/cloud/media/photo/content"))
            .await
            .unwrap();
        assert!(content.status().is_success());
        let headers = mock.media_headers.lock().unwrap().pop().unwrap();
        assert!(!headers.contains_key(IF_NONE_MATCH) && !headers.contains_key(IF_MODIFIED_SINCE));
        server.abort();
    }

    #[test]
    fn cookie_解析保留等号并拒绝多行内容() {
        let values = parse_cookie_header("\u{feff}alpha=1; token=a+b/c==; __puus=old\r\n").unwrap();
        assert_eq!(values["token"], "a+b/c==");
        assert!(parse_cookie_header("alpha=1\nbeta=2").is_err());
    }

    #[tokio::test]
    async fn cookie_副本并发更新原子覆盖且取消等待仍落盘() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("cookie.txt");
        fs::write(&path, "session=base").unwrap();
        let store = CookieStore::load(path.clone()).await.unwrap();
        let guard = store.inner.persist_lock.lock().await;
        let mut headers = HeaderMap::new();
        headers.insert(SET_COOKIE, HeaderValue::from_static("session=renewed"));
        {
            let mut task = std::pin::pin!(store.merge_response_headers(&headers));
            assert!(futures_util::poll!(&mut task).is_pending());
            assert_eq!(store.inner.version.load(Ordering::Acquire), 1);
        }
        assert_eq!(fs::read_to_string(&path).unwrap(), "session=base");
        drop(guard);
        tokio::time::timeout(Duration::from_secs(5), async {
            while store.inner.persisted_version.load(Ordering::Acquire) < 1 {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), "session=renewed");
        join_all((0..20).map(|i| {
            let copy = store.clone();
            async move {
                let mut headers = HeaderMap::new();
                headers.insert(
                    SET_COOKIE,
                    HeaderValue::from_str(&format!("key{i}={i}")).unwrap(),
                );
                assert!(copy.merge_response_headers(&headers).await.unwrap());
            }
        }))
        .await;
        assert_eq!(store.inner.version.load(Ordering::Acquire), 21);
        assert_eq!(store.inner.persisted_version.load(Ordering::Acquire), 21);
        let disk = fs::read_to_string(&path).unwrap();
        assert_eq!(disk, store.header().await);
        assert_eq!(parse_cookie_header(&disk).unwrap().len(), 21);
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(path).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
    }

    #[tokio::test]
    async fn cookie_替换失败不推进版本且空响应可重试() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("cookie.txt");
        fs::create_dir(&path).unwrap();
        let store = CookieStore::new(path.clone(), BTreeMap::new());
        let mut headers = HeaderMap::new();
        headers.insert(SET_COOKIE, HeaderValue::from_static("__puus=latest"));
        assert!(store.merge_response_headers(&headers).await.is_err());
        assert_eq!(store.inner.version.load(Ordering::Acquire), 1);
        assert_eq!(store.inner.persisted_version.load(Ordering::Acquire), 0);
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
        fs::remove_dir(&path).unwrap();
        assert!(
            !store
                .clone()
                .merge_response_headers(&HeaderMap::new())
                .await
                .unwrap()
        );
        assert_eq!(store.inner.persisted_version.load(Ordering::Acquire), 1);
        assert_eq!(fs::read_to_string(path).unwrap(), "__puus=latest");
    }

    #[tokio::test]
    async fn set_cookie_自动替换并持久化短期凭据() {
        let directory = tempdir().unwrap();
        let path = directory.path().join("cookie.txt");
        fs::write(&path, "alpha=1; __puus=old").unwrap();
        let store = CookieStore::load(path.clone()).await.unwrap();
        let mut headers = HeaderMap::new();
        headers.append(
            SET_COOKIE,
            HeaderValue::from_static("__puus=new-value; Path=/; Secure; HttpOnly"),
        );

        assert!(store.merge_response_headers(&headers).await.unwrap());
        assert_eq!(store.header().await, "__puus=new-value; alpha=1");
        assert_eq!(
            fs::read_to_string(path).unwrap(),
            "__puus=new-value; alpha=1"
        );
    }

    #[tokio::test]
    async fn max_age_为零时删除失效_cookie() {
        let directory = tempdir().unwrap();
        let path = directory.path().join("cookie.txt");
        fs::write(&path, "alpha=1; expired=old").unwrap();
        let store = CookieStore::load(path).await.unwrap();
        let mut headers = HeaderMap::new();
        headers.append(
            SET_COOKIE,
            HeaderValue::from_static("expired=; Max-Age=0; Path=/"),
        );

        assert!(store.merge_response_headers(&headers).await.unwrap());
        assert_eq!(store.header().await, "alpha=1");
    }

    #[test]
    fn 只接受夸克_https_资源地址() {
        assert!(
            validate_quark_url(&Url::parse("https://dl-pc-zb.drive.quark.cn/file").unwrap())
                .is_ok()
        );
        assert!(validate_quark_url(&Url::parse("http://drive.quark.cn/file").unwrap()).is_err());
        assert!(validate_quark_url(&Url::parse("https://example.com/file").unwrap()).is_err());
    }

    #[test]
    fn 媒体类型优先使用对象分类并兼容扩展名() {
        let entry = |name: &str, category: &str| ListEntry {
            fid: "fid".to_owned(),
            file_name: name.to_owned(),
            size: 1,
            updated_at: 1,
            dir: false,
            file_type: 1,
            obj_category: category.to_owned(),
            format_type: String::new(),
            thumbnail: String::new(),
            big_thumbnail: String::new(),
            preview_url: String::new(),
        };
        assert_eq!(
            media_kind(&entry("课程.bin", "video")),
            Some(CloudMediaKind::Video)
        );
        assert_eq!(
            media_kind(&entry("照片.HEIC", "")),
            Some(CloudMediaKind::Photo)
        );
        assert_eq!(
            media_kind(&entry("照片.heic", "")),
            Some(CloudMediaKind::Photo)
        );
    }

    fn huawei_mp4() -> Vec<u8> {
        let mut probe = Vec::new();
        probe.extend_from_slice(&24u32.to_be_bytes());
        probe.extend_from_slice(b"ftyp");
        probe.extend_from_slice(&[0; 16]);
        probe.extend_from_slice(&8u32.to_be_bytes());
        probe.extend_from_slice(b"moov");
        probe.extend_from_slice(&16u32.to_be_bytes());
        probe.extend_from_slice(b"mdat");
        probe.extend_from_slice(&[1; 8]);
        probe.extend_from_slice(b"modelJADAL50buildVersion4.2.0debugVideoInfo");
        probe.resize(176, 0);
        probe
    }

    #[test]
    fn 识别_moov_在前且_mdat_后追加华为调试数据的_mp4() {
        let probe = huawei_mp4();
        assert_eq!(
            detect_mp4_media_end(&probe, probe.len() as u64, 0, false),
            Mp4ProbeState::CandidateEnd(48)
        );
        assert!(is_huawei_debug_video_trailer(&probe[48..]));
        assert!(!is_huawei_debug_video_trailer(b"free ordinary metadata"));
    }

    #[test]
    fn 完整遍历与非法或跨窗口的_box_头分开判断() {
        use Mp4ProbeState::*;

        let media = huawei_mp4();
        assert_eq!(
            detect_mp4_media_end(&media[..48], 48, 0, false),
            ConfirmedNoTrailer
        );
        assert_eq!(
            detect_mp4_media_end(&media[..32], 32, 0, false),
            ConfirmedNoTrailer
        );
        assert_eq!(
            detect_mp4_media_end(&media[..36], 36, 0, false),
            Inconclusive
        );
        assert_eq!(
            detect_mp4_media_end(&media[..40], 47, 0, false),
            Inconclusive
        );
        assert_eq!(
            detect_mp4_media_end(&media[..36], 176, 0, false),
            ContinueAt {
                offset: 32,
                saw_moov: true
            }
        );
        let mut extended = b"\0\0\0\x01mdat".to_vec();
        extended.extend_from_slice(&15u64.to_be_bytes());
        assert_eq!(detect_mp4_media_end(&extended, 176, 32, true), Inconclusive);
    }

    #[test]
    fn 裁剪_mp4_后保留单段_range_语义() {
        assert_eq!(
            sanitize_range(None, 100),
            SanitizedRange::Full { start: 0, end: 99 }
        );
        assert_eq!(
            sanitize_range(Some("bytes=10-"), 100),
            SanitizedRange::Partial { start: 10, end: 99 }
        );
        assert_eq!(
            sanitize_range(Some("bytes=90-120"), 100),
            SanitizedRange::Partial { start: 90, end: 99 }
        );
        assert_eq!(
            sanitize_range(Some("bytes=-8"), 100),
            SanitizedRange::Partial { start: 92, end: 99 }
        );
        assert_eq!(
            sanitize_range(Some("bytes=100-"), 100),
            SanitizedRange::Unsatisfiable
        );
    }

    #[test]
    fn 大范围按顺序拆成固定大小分片() {
        assert_eq!(
            split_byte_range(2, 10, 4),
            vec![
                ByteRange { start: 2, end: 5 },
                ByteRange { start: 6, end: 9 },
                ByteRange { start: 10, end: 10 },
            ]
        );
        assert_eq!(
            stream_range_length(SanitizedRange::Partial { start: 2, end: 10 }),
            9
        );
        assert_eq!(
            parse_content_range("bytes 2-5/10"),
            Some((ByteRange { start: 2, end: 5 }, 10))
        );
    }

    async fn mock_cloud(mock: &MockQuarkState, cookie_path: &Path) -> QuarkCloud {
        fs::write(cookie_path, "session=base; __puus=old").unwrap();
        QuarkCloud::build(
            ("/菠萝乐园".into(), "/菠萝早教".into()),
            CookieStore::load(cookie_path.to_owned()).await.unwrap(),
            Url::parse(&format!("{}/1/clouddrive/", mock.base_url)).unwrap(),
            Url::parse(&format!("{}/account/info", mock.base_url)).unwrap(),
            Duration::from_secs(60),
            Duration::from_secs(60),
            None,
        )
        .unwrap()
    }

    async fn assert_media_response(
        content: CloudContentResponse,
        expected_status: StatusCode,
        expected_range: Option<&str>,
        expected_length: u64,
        expected_body: &[u8],
    ) {
        let (status, length, range, body) = match content {
            CloudContentResponse::Upstream {
                response,
                status_override,
            } => {
                let headers = response.headers();
                assert_eq!(headers[ACCEPT_RANGES], "bytes");
                (
                    status_override.unwrap_or(response.status()),
                    headers[CONTENT_LENGTH]
                        .to_str()
                        .unwrap()
                        .parse::<u64>()
                        .unwrap(),
                    headers
                        .get(CONTENT_RANGE)
                        .map(|v| v.to_str().unwrap().to_owned()),
                    response.bytes().await.unwrap().to_vec(),
                )
            }
            CloudContentResponse::Streamed {
                mut stream,
                status,
                content_length,
                content_range,
                content_type,
            } => {
                assert_eq!(content_type.as_deref(), Some("video/mp4"));
                let mut body = Vec::new();
                while let Some(chunk) = stream.next().await {
                    body.extend(chunk.unwrap());
                }
                (status, content_length, content_range, body)
            }
        };
        assert_eq!(status, expected_status);
        assert_eq!(length, expected_length);
        assert_eq!(range.as_deref(), expected_range);
        assert_eq!(body, expected_body);
    }

    #[test]
    fn 双根规范化后拒绝相同父子与非法路径段() {
        assert_eq!(normalize_root_path("测试", "/").unwrap(), "/");
        assert_eq!(
            catalog_roots("/课程/".into(), "/课程2///".into()).unwrap(),
            ("/课程".into(), "/课程2".into())
        );
        for (a, b) in [
            ("/a/", "/a"),
            ("/a", "/a/b"),
            ("/a/b", "/a/"),
            ("/", "/b"),
            ("/a", "/"),
        ] {
            assert!(catalog_roots(a.into(), b.into()).is_err());
        }
        for invalid in ["", "a", "/a/../b", "/./a", "/a//b", "/a\\b", "/a/\0"] {
            assert!(catalog_roots(invalid.into(), "/b".into()).is_err());
            assert!(catalog_roots("/b".into(), invalid.into()).is_err());
        }
    }

    #[tokio::test]
    async fn 单根缺失独立降级且双根缺失或同一目录拒绝发布() {
        let (mock, server) = start_mock_quark().await;
        let dir = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &dir.path().join("cookie.txt")).await;
        let first = cloud.load_catalog().await.unwrap();
        assert_eq!(
            *mock.path_requests.lock().unwrap(),
            [
                json!({"file_path":["/菠萝乐园"],"namespace":"0"}),
                json!({"file_path":["/菠萝早教"],"namespace":"0"})
            ]
        );
        assert_eq!((first.videos.len(), first.photos.len()), (1, 1));
        assert!(first.early_learning_videos.is_empty());
        mock.roots
            .lock()
            .unwrap()
            .insert("/菠萝早教".into(), json!({"fid":"root"}));
        assert!(matches!(
            cloud.refresh_catalog(Some(first.revision)).await,
            Err(QuarkCloudError::Unavailable)
        ));
        mock.roots
            .lock()
            .unwrap()
            .insert("/菠萝乐园".into(), json!({"fid":""}));
        let second = cloud.refresh_catalog(Some(first.revision)).await.unwrap();
        assert!(second.videos.is_empty() && second.photos.is_empty());
        assert_eq!(second.entries.len(), 1);
        assert_eq!(second.early_learning_videos[0].folder_path, "课程");
        assert!(second.get("photo").is_none());
        mock.roots
            .lock()
            .unwrap()
            .insert("/菠萝早教".into(), json!({}));
        assert!(matches!(
            cloud.refresh_catalog(Some(second.revision)).await,
            Err(QuarkCloudError::RootNotFound)
        ));
        assert!(Arc::ptr_eq(&second, &cloud.cached_catalog().await.unwrap()));
        server.abort();
    }

    #[tokio::test]
    async fn 早教根查询认证限流或接口异常不降级也不重试() {
        let (mock, server) = start_mock_quark().await;
        let dir = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &dir.path().join("cookie.txt")).await;
        for (status, expected) in [
            (401, QuarkCloudError::Unauthorized),
            (429, QuarkCloudError::RateLimited),
            (500, QuarkCloudError::Unavailable),
        ] {
            mock.path_requests.lock().unwrap().clear();
            mock.roots
                .lock()
                .unwrap()
                .insert("/菠萝早教".into(), json!(status));
            assert_eq!(cloud.load_catalog().await.err(), Some(expected));
            assert_eq!(mock.path_requests.lock().unwrap().len(), 2);
            assert!(cloud.cached_catalog().await.is_none());
        }
        server.abort();
    }

    #[tokio::test]
    async fn 早教只收录视频并按相对目录文件名和标识自然排序() {
        let (mock, server) = start_mock_quark().await;
        let dir = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &dir.path().join("cookie.txt")).await;
        mock.roots
            .lock()
            .unwrap()
            .insert("/菠萝早教".into(), json!({"fid":"early"}));
        mock.directories.lock().unwrap().extend([
            (
                "early".into(),
                json!([
                    {"fid":"ten","file_name":"第10课","dir":true},
                    {"fid":"two","file_name":"第2课","dir":true},
                    {"fid":"skip","file_name":"插图.png","file_type":1},
                    {"fid":"root-video","file_name":".mp4","file_type":1}
                ]),
            ),
            (
                "ten".into(),
                json!([{"fid":"last","file_name":"复习.mov","file_type":1}]),
            ),
            (
                "two".into(),
                json!([{"fid":"nested","file_name":"动画","dir":true}]),
            ),
            (
                "nested".into(),
                json!([
                    {"fid":"z","file_name":"第10集.mkv","file_type":1},
                    {"fid":"b","file_name":"第2集.MP4","file_type":1},
                    {"fid":"a","file_name":"第2集.MP4","file_type":1},
                    {"fid":"c","file_name":"第2集.mp4","file_type":1}
                ]),
            ),
        ]);
        let snapshot = cloud.load_catalog().await.unwrap();
        assert_eq!(snapshot.videos.len(), 1);
        assert_eq!(snapshot.photos.len(), 1);
        assert_eq!(snapshot.entries.len(), 8);
        assert!(snapshot.get("skip").is_none());
        assert_eq!(snapshot.get("video").unwrap().folder_path, "");
        let videos: Vec<_> = snapshot
            .early_learning_videos
            .iter()
            .map(|v| (v.item.id.as_str(), v.folder_path.as_str(), v.title.as_str()))
            .collect();
        assert_eq!(
            videos,
            [
                ("root-video", "", ".mp4"),
                ("a", "第2课/动画", "第2集"),
                ("b", "第2课/动画", "第2集"),
                ("c", "第2课/动画", "第2集"),
                ("z", "第2课/动画", "第10集"),
                ("last", "第10课", "复习"),
            ]
        );
        server.abort();
    }

    #[tokio::test]
    async fn 跨根重复文件取最后归属且目录移动递增代次并共用直连租约() {
        let (mock, server) = start_mock_quark().await;
        let dir = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &dir.path().join("cookie.txt")).await;
        let first = cloud.load_catalog().await.unwrap();
        mock.roots
            .lock()
            .unwrap()
            .insert("/菠萝早教".into(), json!({"fid":"early"}));
        // 两个根返回同名同大小同时间的同一文件，仅归属改变。
        let moved = cloud.refresh_catalog(Some(first.revision)).await.unwrap();
        assert_eq!(moved.generation, first.generation + 1);
        assert_eq!(moved.entries.len(), 2);
        assert_eq!(moved.index_by_id.len(), 2);
        assert!(moved.videos.is_empty());
        assert_eq!(moved.photos.len(), 1);
        assert_eq!(moved.early_learning_videos.len(), 1);
        assert_eq!(moved.early_learning_videos[0].item.id, "video");
        assert_eq!(
            moved.get("video").unwrap().scope,
            QuarkCatalogScope::EarlyLearning
        );
        assert_eq!(
            cloud
                .find_media(CloudMediaKind::Video, "video")
                .await
                .unwrap(),
            None
        );
        let repeated = cloud.refresh_catalog(Some(moved.revision)).await.unwrap();
        assert_eq!(repeated.generation, moved.generation);
        mock.directories.lock().unwrap().insert(
            "early".into(),
            json!([{"fid":"child","dir":true,"file_name":"新目录"}]),
        );
        let nested = cloud
            .refresh_catalog(Some(repeated.revision))
            .await
            .unwrap();
        assert_eq!(nested.generation, moved.generation + 1);
        assert_eq!(nested.get("video").unwrap().folder_path, "新目录");
        let media = huawei_mp4();
        mock.responses.lock().unwrap().extend([
            full_probe(media.clone()),
            partial_response("bytes 48-175/9437184", media[48..].to_vec()),
        ]);
        let edge = cloud.edge_lease("video", false).await.unwrap();
        let android = cloud.android_lease("video", false).await.unwrap();
        assert_eq!(edge.playable_size, 48);
        assert_eq!(android.playable_size, 48);
        assert_eq!(
            *mock.media_ranges.lock().unwrap(),
            ["bytes=0-262143", "bytes=48-175"]
        );
        server.abort();
    }

    #[tokio::test]
    async fn 目录换签和乱序不改变代次而业务变化递增() {
        let (mock, server) = start_mock_quark().await;
        let dir = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &dir.path().join("cookie.txt")).await;
        let first = cloud.load_catalog().await.unwrap();
        assert_eq!(first.generation, 1);
        let mut entries = first.entries.clone();
        entries.reverse();
        entries[0].thumbnail_source = None;
        let refreshed = cloud.publish_catalog(entries.clone()).await;
        assert_eq!(refreshed.generation, 1);
        assert!(
            refreshed
                .get(&entries[0].item.id)
                .unwrap()
                .thumbnail_source
                .is_none()
        );
        entries[0].item.modified_at += 1;
        assert_eq!(cloud.publish_catalog(entries.clone()).await.generation, 2);
        entries[0].item.file_name.push_str(".new");
        assert_eq!(cloud.publish_catalog(entries.clone()).await.generation, 3);
        entries[1] = entries[0].clone();
        assert_eq!(cloud.publish_catalog(entries.clone()).await.generation, 4);
        entries.pop();
        assert_eq!(cloud.publish_catalog(entries).await.generation, 4);
        assert_eq!(cloud.publish_catalog(vec![]).await.generation, 5);
        server.abort();
    }

    #[tokio::test]
    async fn 列表软过期立即返回旧快照且后台单飞发布新代次并同步校验媒体() {
        let (mock, server) = start_mock_quark().await;
        let dir = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &dir.path().join("cookie.txt")).await;
        let initial = cloud.catalog_snapshot_swr().await.unwrap();
        assert!(Arc::ptr_eq(
            &initial,
            &cloud.catalog_snapshot_swr().await.unwrap()
        ));
        drop(initial);
        let old = age_catalog(&cloud, 60).await;
        mock.directories
            .lock()
            .unwrap()
            .insert("child".into(), json!([]));

        let flight = start_stale_refresh(&cloud, &old).await;
        let lookup = cloud.find_entry("video");
        tokio::pin!(lookup);
        assert!(futures_util::poll!(&mut lookup).is_pending());
        let latest = wait_for_flight(flight).await.unwrap();
        assert_eq!(latest.revision, old.revision + 1);
        assert_eq!(latest.generation, old.generation + 1);
        assert!(latest.get("video").is_none());
        assert!(matches!(lookup.await, Err(QuarkCloudError::NotFound)));
        assert_eq!(
            cloud.inner.missing_ids.lock().await["video"].0,
            latest.revision
        );
        assert!(Arc::ptr_eq(
            &latest,
            &cloud.catalog_snapshot_swr().await.unwrap()
        ));
        assert_eq!(mock.catalog_requests.lock().unwrap().len(), 2);
        server.abort();
    }

    async fn age_catalog(cloud: &QuarkCloud, seconds: u64) -> Arc<CatalogSnapshot> {
        let mut catalog = cloud.inner.catalog.lock().await;
        let snapshot = catalog.as_mut().unwrap();
        Arc::get_mut(snapshot).unwrap().loaded_at = Instant::now() - Duration::from_secs(seconds);
        Arc::clone(snapshot)
    }

    async fn start_stale_refresh(
        cloud: &QuarkCloud,
        old: &Arc<CatalogSnapshot>,
    ) -> Flight<Arc<CatalogSnapshot>> {
        // 暂停上游，确保旧快照先返回，并单独观察后台发起的刷新。
        let _blocked = cloud.inner.api_request_lock.lock().await;
        tokio::time::timeout(Duration::from_secs(3), async {
            for _ in 0..3 {
                assert!(Arc::ptr_eq(
                    old,
                    &cloud.catalog_snapshot_swr().await.unwrap()
                ));
            }
            loop {
                if let Some(flight) = cloud.inner.in_flight_catalog.lock().await.clone() {
                    return flight;
                }
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap()
    }

    #[tokio::test]
    async fn 列表后台刷新失败保留原快照且媒体校验仍同步报错() {
        let (mock, server) = start_mock_quark().await;
        let dir = tempdir().unwrap();
        let mut cloud = mock_cloud(&mock, &dir.path().join("cookie.txt")).await;
        Arc::get_mut(&mut cloud.inner).unwrap().cache_ttl = Duration::from_secs(120);
        cloud.load_catalog().await.unwrap();
        let old = age_catalog(&cloud, 601).await;
        *mock.catalog_status.lock().unwrap() = StatusCode::BAD_GATEWAY;
        let flight = start_stale_refresh(&cloud, &old).await;
        assert!(matches!(
            wait_for_flight(flight).await,
            Err(QuarkCloudError::Unavailable)
        ));
        assert!(Arc::ptr_eq(
            &old,
            cloud.inner.catalog.lock().await.as_ref().unwrap()
        ));
        assert!(matches!(
            cloud.find_entry("video").await,
            Err(QuarkCloudError::Unavailable)
        ));
        assert_eq!(mock.catalog_requests.lock().unwrap().len(), 3);
        server.abort();
    }

    #[tokio::test]
    async fn 列表硬过期或缓存禁用时必须同步刷新() {
        for (ttl, age) in [(30, 600), (120, 1200), (0, 0)] {
            let (mock, server) = start_mock_quark().await;
            let dir = tempdir().unwrap();
            let mut cloud = mock_cloud(&mock, &dir.path().join("cookie.txt")).await;
            Arc::get_mut(&mut cloud.inner).unwrap().cache_ttl = Duration::from_secs(ttl);
            cloud.catalog_snapshot_swr().await.unwrap();
            let old = age_catalog(&cloud, age).await;
            *mock.catalog_status.lock().unwrap() = StatusCode::BAD_GATEWAY;
            assert!(matches!(
                cloud.catalog_snapshot_swr().await,
                Err(QuarkCloudError::Unavailable)
            ));
            *mock.catalog_status.lock().unwrap() = StatusCode::OK;
            let latest = cloud.catalog_snapshot_swr().await.unwrap();
            assert_eq!(latest.revision, old.revision + 1);
            assert_eq!(latest.generation, old.generation);
            assert_eq!(mock.catalog_requests.lock().unwrap().len(), 3);
            server.abort();
        }
    }

    #[tokio::test]
    async fn 目录快照按索引查找且并发强刷仅扫描一次() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        let first = cloud.load_catalog().await.unwrap();
        assert!(Arc::ptr_eq(&first, &cloud.cached_catalog().await.unwrap()));
        let index = first.index_by_id["video"];
        assert!(std::ptr::eq(
            first.get("video").unwrap(),
            &first.entries[index]
        ));
        let video = cloud
            .find_media(CloudMediaKind::Video, "video")
            .await
            .unwrap();
        assert_eq!(video.as_ref(), Some(&first.entries[index].item));
        assert_eq!(
            cloud.find_media(CloudMediaKind::Photo, "video").await,
            Ok(None)
        );
        assert_eq!(
            cloud.find_media(CloudMediaKind::Video, "missing").await,
            Ok(None)
        );
        assert_eq!(mock.catalog_requests.lock().unwrap().len(), 1);

        let results = join_all((0..12).map(|_| cloud.refresh_catalog(Some(first.revision)))).await;
        let latest = cloud.refresh_catalog(Some(first.revision)).await.unwrap();
        assert_eq!(latest.revision, first.revision + 1);
        assert_eq!(latest.generation, first.generation);
        for result in results {
            assert!(Arc::ptr_eq(&result.unwrap(), &latest));
        }
        assert_eq!(mock.catalog_requests.lock().unwrap().len(), 2);
        assert!(cloud.inner.in_flight_catalog.lock().await.is_none());
        server.abort();
    }

    #[tokio::test]
    async fn 目录并发失败共享错误且负缓存只记录本代确认缺失() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        cloud.load_catalog().await.unwrap();
        for (status, error) in [
            (StatusCode::BAD_GATEWAY, QuarkCloudError::Unavailable),
            (StatusCode::TOO_MANY_REQUESTS, QuarkCloudError::RateLimited),
            (
                StatusCode::SERVICE_UNAVAILABLE,
                QuarkCloudError::Unavailable,
            ),
            (StatusCode::UNAUTHORIZED, QuarkCloudError::Unauthorized),
        ] {
            *mock.catalog_status.lock().unwrap() = status;
            let results = join_all((0..8).map(|_| cloud.ensure_entry("missing"))).await;
            assert_eq!(results, vec![Err(error); 8]);
            assert!(cloud.inner.missing_ids.lock().await.is_empty());
        }
        // 认证失败由现有 API 层重试一次，其他失败每轮只发一次请求。
        assert_eq!(
            *mock.catalog_requests.lock().unwrap(),
            [
                StatusCode::OK,
                StatusCode::BAD_GATEWAY,
                StatusCode::TOO_MANY_REQUESTS,
                StatusCode::SERVICE_UNAVAILABLE,
                StatusCode::UNAUTHORIZED,
                StatusCode::UNAUTHORIZED,
            ]
        );
        *mock.catalog_status.lock().unwrap() = StatusCode::OK;
        let before = Instant::now();
        for _ in 0..2 {
            assert_eq!(
                cloud.ensure_entry("missing").await,
                Err(QuarkCloudError::NotFound)
            );
        }
        assert_eq!(mock.catalog_requests.lock().unwrap().len(), 7);
        let (revision, expires) = cloud.inner.missing_ids.lock().await["missing"];
        assert!(expires >= before + Duration::from_secs(15));
        assert!(expires <= Instant::now() + Duration::from_secs(15));
        cloud
            .inner
            .missing_ids
            .lock()
            .await
            .get_mut("missing")
            .unwrap()
            .1 = Instant::now();
        assert_eq!(
            cloud.ensure_entry("missing").await,
            Err(QuarkCloudError::NotFound)
        );
        let current = cloud.cached_catalog().await.unwrap();
        assert_eq!(current.revision, revision + 1);
        cloud.refresh_catalog(Some(current.revision)).await.unwrap();
        assert!(cloud.inner.missing_ids.lock().await.is_empty());
        cloud.remember_missing_id("missing", current.revision).await;
        assert!(cloud.inner.missing_ids.lock().await.is_empty());
        assert_eq!(
            cloud.ensure_entry("missing").await,
            Err(QuarkCloudError::NotFound)
        );
        assert_eq!(mock.catalog_requests.lock().unwrap().len(), 10);
        server.abort();
    }

    #[tokio::test]
    async fn 边缘跳转不等待预热且四个许可耗尽后跳过并与回源共享单飞() {
        use crate::{api::tests::test_app_with_cloud, cloud::CloudSource};
        use axum::http::{Request, header::LOCATION};
        use tokio::time::timeout;
        use tower::ServiceExt;

        let (mock, server) = start_mock_quark().await;
        let dir = tempdir().unwrap();
        let mut cloud = mock_cloud(&mock, &dir.path().join("cookie.txt")).await;
        cloud.prewarm_edge_lease("photo".into());
        assert_eq!(cloud.inner.prewarm_permits.available_permits(), 4);
        Arc::get_mut(&mut cloud.inner).unwrap().edge_relay = Some(crate::edge::tests::relay());
        cloud.load_catalog().await.unwrap();
        let (_root, app) = test_app_with_cloud(Some(CloudSource::Quark(cloud.clone())));
        let request = Request::builder()
            .uri("/api/v1/cloud/media/video/direct")
            .header(
                "authorization",
                format!("Bearer {}", crate::auth::TEST_SESSION_TOKEN),
            )
            .body(Body::empty())
            .unwrap();

        // 目录已就绪，阻止直链请求完成，验证跳转不等待租约。
        let blocked = cloud.inner.api_request_lock.lock().await;
        let response = timeout(Duration::from_secs(3), app.oneshot(request))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(response.status(), StatusCode::TEMPORARY_REDIRECT);
        assert!(
            response.headers()[LOCATION]
                .to_str()
                .unwrap()
                .starts_with("https://edge.example.test/")
        );
        let permits = &cloud.inner.prewarm_permits;
        assert_eq!(permits.available_permits(), 3);
        for _ in 0..3 {
            cloud.prewarm_edge_lease("video".into());
        }
        assert_eq!(permits.available_permits(), 0);
        cloud.prewarm_edge_lease("photo".into());
        let media = huawei_mp4();
        mock.responses.lock().unwrap().extend([
            full_probe(media.clone()),
            partial_response("bytes 48-175/9437184", media[48..].to_vec()),
        ]);
        drop(blocked);
        let lease = cloud.edge_lease("video", false).await.unwrap();
        assert_eq!(lease.playable_size, 48);
        let _returned = timeout(Duration::from_secs(3), permits.acquire_many(4))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(*mock.downloads.lock().unwrap(), 1);
        assert_eq!(
            *mock.media_ranges.lock().unwrap(),
            ["bytes=0-262143", "bytes=48-175"]
        );
        assert!(
            !cloud
                .inner
                .resolved_links
                .lock()
                .await
                .contains_key("photo")
        );
        server.abort();
    }

    #[tokio::test]
    async fn 直链并发普通解析与强刷各请求一次且旧链接失效不误删新链接() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        let mut urls = Vec::new();
        for force in [false, true] {
            let results =
                join_all((0..12).map(|_| cloud.resolve_download_url("video", force))).await;
            let cached = cloud.resolve_download_url("video", false).await.unwrap();
            for result in results {
                assert_eq!(result.as_ref(), Ok(&cached));
            }
            urls.push(cached);
            assert_eq!(*mock.downloads.lock().unwrap(), urls.len());
            assert!(cloud.inner.in_flight_links.lock().await.is_empty());
        }
        assert_ne!(urls[0], urls[1]);
        cloud
            .invalidate_download_url_if_matches("video", &urls[0])
            .await;
        assert_eq!(
            cloud.resolve_download_url("video", false).await.unwrap(),
            urls[1]
        );
        cloud
            .invalidate_download_url_if_matches("video", &urls[1])
            .await;
        assert!(
            !cloud
                .inner
                .resolved_links
                .lock()
                .await
                .contains_key("video")
        );
        server.abort();
    }

    #[tokio::test]
    async fn 递归目录与_range_代理自动使用并持久化最新_cookie() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cookie_path = directory.path().join("cookie.txt");
        let cloud = mock_cloud(&mock, &cookie_path).await;

        let videos = cloud.list_media(CloudMediaKind::Video).await.unwrap();
        let photos = cloud.list_media(CloudMediaKind::Photo).await.unwrap();
        assert_eq!(videos.len(), 1);
        assert_eq!(videos[0].id, "video");
        assert_eq!(photos.len(), 1);
        assert_eq!(photos[0].id, "photo");
        assert_eq!(photos[0].modified_at, 1_700_000_000);

        let content = cloud
            .proxy_content("video", Method::GET, Some("bytes=2-5"))
            .await
            .unwrap();
        assert_media_response(
            content,
            StatusCode::PARTIAL_CONTENT,
            Some("bytes 2-5/9437184"),
            4,
            b"2345",
        )
        .await;
        assert_eq!(*mock.media_range.lock().unwrap(), "bytes=2-5");
        assert!(
            mock.media_cookie
                .lock()
                .unwrap()
                .contains("__puus=download-refreshed")
        );
        let persisted = fs::read_to_string(cookie_path).unwrap();
        assert!(persisted.contains("session=base"));
        assert!(persisted.contains("__puus=download-refreshed"));
        assert!(!persisted.contains("__puus=old"));
        server.abort();
    }

    fn partial_response(range: &str, body: impl Into<Body>) -> AxumResponse {
        AxumResponse::builder()
            .status(StatusCode::PARTIAL_CONTENT)
            .header(CONTENT_RANGE, range)
            .body(body.into())
            .unwrap()
    }

    fn full_probe(mut prefix: Vec<u8>) -> AxumResponse {
        prefix.resize(MP4_PROBE_PREFIX_BYTES as usize, 0);
        partial_response("bytes 0-262143/9437184", prefix)
    }

    fn large_moov_probe() -> AxumResponse {
        let mut prefix = huawei_mp4()[..32].to_vec();
        // 只构造首片，moov 从偏移 24 延伸到 2 MiB。
        prefix[24..28].copy_from_slice(&(2_097_152u32 - 24).to_be_bytes());
        full_probe(prefix)
    }

    #[tokio::test]
    async fn 头部_200_和_206_正文短读均不缓存且恢复后仍裁剪() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        let media = huawei_mp4();
        for head in [
            AxumResponse::new(Body::from(media[..24].to_vec())),
            partial_response("bytes 0-262143/9437184", media[..24].to_vec()),
        ] {
            mock.responses.lock().unwrap().push_back(head);
            assert!(matches!(
                cloud.edge_lease("video", false).await,
                Err(QuarkCloudError::Unavailable)
            ));
            assert!(cloud.inner.playable_sizes.lock().await.is_empty());
        }
        mock.responses.lock().unwrap().extend([
            full_probe(media.clone()),
            partial_response("bytes 48-175/9437184", media[48..].to_vec()),
        ]);
        let lease = cloud.edge_lease("video", false).await.unwrap();
        assert_eq!(lease.playable_size, 48);
        assert_eq!(
            cloud.inner.playable_sizes.lock().await["video"].playable_size,
            48
        );
        server.abort();
    }

    #[tokio::test]
    async fn 前缀末八字节容纳_mdat_头时一次探测即确认完整视频() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        let mut prefix = huawei_mp4()[..32].to_vec();
        let mdat_offset = 256 * 1024 - 8u32;
        prefix[24..28].copy_from_slice(&(mdat_offset - 24).to_be_bytes());
        prefix.resize(mdat_offset as usize, 0);
        prefix.extend_from_slice(&(9 * 1024 * 1024 - mdat_offset).to_be_bytes());
        prefix.extend_from_slice(b"mdat");
        mock.responses.lock().unwrap().push_back(full_probe(prefix));

        let lease = cloud.edge_lease("video", false).await.unwrap();
        assert_eq!(lease.playable_size, 9 * 1024 * 1024);
        assert_eq!(*mock.media_ranges.lock().unwrap(), ["bytes=0-262143"]);
        server.abort();
    }

    #[tokio::test]
    async fn 大_moov_只跳读十六字节_mdat_头并裁剪华为尾部() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        let media = huawei_mp4();
        mock.responses.lock().unwrap().extend([
            large_moov_probe(),
            partial_response("bytes 2097152-2097167/9437184", media[32..48].to_vec()),
            partial_response("bytes 2097168-2097295/9437184", media[48..].to_vec()),
        ]);
        let lease = cloud.android_lease("video", false).await.unwrap();
        assert_eq!(lease.playable_size, 2_097_168);
        assert_eq!(
            *mock.media_ranges.lock().unwrap(),
            [
                "bytes=0-262143",
                "bytes=2097152-2097167",
                "bytes=2097168-2097295"
            ]
        );
        server.abort();
    }

    #[tokio::test]
    async fn 跳读拒绝错误状态范围总长和正文长度且不缓存() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        let header = &huawei_mp4()[32..48];
        for hop in [
            AxumResponse::new(Body::from(header.to_vec())),
            partial_response("bytes 2097153-2097168/9437184", header.to_vec()),
            partial_response("bytes 2097152-2097167/9437185", header.to_vec()),
            partial_response("bytes 2097152-2097167/9437184", header[..15].to_vec()),
            partial_response("bytes 2097152-2097167/9437184", vec![0; 17]),
        ] {
            mock.responses
                .lock()
                .unwrap()
                .extend([large_moov_probe(), hop]);
            assert!(matches!(
                cloud.edge_lease("video", false).await,
                Err(QuarkCloudError::Unavailable)
            ));
            assert!(cloud.inner.playable_sizes.lock().await.is_empty());
            assert_eq!(*mock.media_range.lock().unwrap(), "bytes=2097152-2097167");
        }
        server.abort();
    }

    #[tokio::test]
    async fn 跳读十六次仍未确认则停止且不缓存() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        mock.responses.lock().unwrap().push_back(large_moov_probe());
        mock.responses.lock().unwrap().extend((0..16).map(|i| {
            let start = 2_097_152 + i * 16;
            partial_response(
                &format!("bytes {start}-{}/9437184", start + 15),
                &b"\0\0\0\x10free12345678"[..],
            )
        }));
        assert!(matches!(
            cloud.edge_lease("video", false).await,
            Err(QuarkCloudError::Unavailable)
        ));
        assert_eq!(mock.media_ranges.lock().unwrap().len(), 17);
        assert!(cloud.inner.playable_sizes.lock().await.is_empty());
        server.abort();
    }

    #[tokio::test]
    async fn 旧链接探测成功也不能覆盖并发强刷的新直链() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        let (entry, _) = cloud.find_entry("video").await.unwrap();
        let old = cloud.resolve_download_url("video", false).await.unwrap();
        let media = huawei_mp4();
        let (release, ready) = tokio::sync::oneshot::channel();
        let tail = Body::from_stream(stream::once(async move {
            ready.await.unwrap();
            Ok::<_, io::Error>(Bytes::from(media).slice(48..))
        }));
        mock.responses.lock().unwrap().extend([
            full_probe(huawei_mp4()),
            partial_response("bytes 48-175/9437184", tail),
        ]);
        let (leader, waiter) = tokio::join!(
            biased;
            cloud.resolve_playable_size(&entry, old.clone()),
            async {
                let fresh = cloud.resolve_download_url("video", true).await.unwrap();
                release.send(()).unwrap();
                cloud.resolve_playable_size(&entry, fresh).await
            }
        );
        let latest = cloud.resolve_download_url("video", false).await.unwrap();
        assert_ne!(old, latest);
        assert_eq!(leader, waiter);
        assert_eq!(waiter, Ok((48, latest)));
        assert_eq!(mock.media_ranges.lock().unwrap().len(), 2);
        server.abort();
    }

    #[tokio::test]
    async fn 探测链接失效只刷新一次并从头重试返回新链接() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        let expired = cloud.resolve_download_url("video", false).await.unwrap();
        let media = huawei_mp4();
        let stale = |status| {
            AxumResponse::builder()
                .status(status)
                .body(Body::empty())
                .unwrap()
        };
        mock.responses.lock().unwrap().extend([
            stale(403),
            full_probe(media.clone()),
            partial_response("bytes 48-175/9437184", media[48..].to_vec()),
        ]);
        cloud.ensure_entry("video").await.unwrap();
        let leases = tokio::time::timeout(
            Duration::from_secs(5),
            join_all((0..12).map(|_| cloud.edge_lease("video", false))),
        )
        .await
        .expect("探测刷新直链不应发生重入死锁");
        let latest = cloud.resolve_download_url("video", false).await.unwrap();
        assert_ne!(latest, expired);
        for lease in leases {
            let lease = lease.unwrap();
            assert_eq!(lease.playable_size, 48);
            assert_eq!(lease.url, latest);
        }
        assert!(cloud.inner.in_flight_probes.lock().await.is_empty());
        assert_eq!(*mock.downloads.lock().unwrap(), 2);
        assert_eq!(
            *mock.media_ranges.lock().unwrap(),
            ["bytes=0-262143", "bytes=0-262143", "bytes=48-175"]
        );

        cloud.inner.playable_sizes.lock().await.clear();
        mock.responses.lock().unwrap().extend([
            large_moov_probe(),
            stale(412),
            full_probe(media),
            stale(401),
        ]);
        assert!(matches!(
            cloud.android_lease("video", false).await,
            Err(QuarkCloudError::Unavailable)
        ));
        assert_eq!(*mock.downloads.lock().unwrap(), 3);
        assert!(mock.responses.lock().unwrap().is_empty());
        assert!(cloud.inner.playable_sizes.lock().await.is_empty());
        server.abort();
    }

    #[tokio::test]
    async fn 超大_200_探测读满前缀即返回不等待剩余正文() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        // 声明 8 GiB，只发送探测窗口后保持连接，整包读取将无法完成。
        let body =
            stream::once(async { Ok::<_, io::Error>(vec![0; MP4_PROBE_PREFIX_BYTES as usize]) })
                .chain(stream::pending());
        mock.responses.lock().unwrap().push_back(
            AxumResponse::builder()
                .header(CONTENT_LENGTH, 8_u64 << 30)
                .body(Body::from_stream(body))
                .unwrap(),
        );
        let lease = tokio::time::timeout(Duration::from_secs(3), cloud.edge_lease("video", false))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(lease.playable_size, 9 * 1024 * 1024);
        assert_eq!(*mock.media_range.lock().unwrap(), "bytes=0-262143");
        server.abort();
    }

    #[tokio::test]
    async fn 头尾探测失败不放行也不缓存并允许重新探测() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        for head in [
            partial_response("bytes 1-262144/9437184", Body::empty()),
            partial_response("bytes 0-23/9437184", Body::empty()),
            AxumResponse::builder()
                .status(206)
                .body(Body::empty())
                .unwrap(),
        ] {
            mock.responses.lock().unwrap().push_back(head);
            assert!(matches!(
                cloud.edge_lease("video", false).await,
                Err(QuarkCloudError::Unavailable)
            ));
        }
        for tail in [
            AxumResponse::builder()
                .status(503)
                .body(Body::empty())
                .unwrap(),
            AxumResponse::new(Body::from(huawei_mp4())),
            partial_response("bytes 47-174/9437184", vec![0; 128]),
            partial_response("bytes 48-175/9437184", vec![0; 127]),
            partial_response("bytes 48-175/9437184", vec![0; 129]),
        ] {
            mock.responses
                .lock()
                .unwrap()
                .extend([full_probe(huawei_mp4()), tail]);
            assert!(matches!(
                cloud.android_lease("video", false).await,
                Err(QuarkCloudError::Unavailable)
            ));
            assert!(cloud.inner.playable_sizes.lock().await.is_empty());
            assert_eq!(*mock.media_range.lock().unwrap(), "bytes=48-175");
        }
        mock.responses.lock().unwrap().extend([
            full_probe(huawei_mp4()),
            partial_response("bytes 48-175/9437184", huawei_mp4()[48..].to_vec()),
        ]);
        assert_eq!(
            cloud
                .edge_lease("video", false)
                .await
                .unwrap()
                .playable_size,
            48
        );
        server.abort();
    }

    #[tokio::test]
    async fn 非零起点拒绝_200_与错位_206_且仅刷新一次() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        mock.responses
            .lock()
            .unwrap()
            .push_back(full_probe(Vec::new()));
        for method in [Method::GET, Method::HEAD] {
            for mismatch in [false, true] {
                mock.responses.lock().unwrap().extend((0..2).map(|_| {
                    if mismatch {
                        partial_response("bytes 1-4/9437184", "1234")
                    } else {
                        AxumResponse::new(Body::from("012345"))
                    }
                }));
                assert!(matches!(
                    cloud
                        .proxy_content("video", method.clone(), Some("bytes=2-5"))
                        .await,
                    Err(QuarkCloudError::Unavailable)
                ));
                assert!(mock.responses.lock().unwrap().is_empty());
            }
        }
        assert_eq!(mock.media_ranges.lock().unwrap().len(), 9);
        server.abort();
    }

    #[tokio::test]
    async fn 华为视频截断实际正文并校验_head_与越界响应() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        let media = huawei_mp4();
        mock.responses.lock().unwrap().extend([
            full_probe(media.clone()),
            partial_response("bytes 48-175/9437184", media[48..].to_vec()),
            AxumResponse::new(Body::from(media.clone())),
            partial_response("bytes 0-175/9437184", media.clone()),
            partial_response("bytes 40-47/9437184", media[40..].to_vec()),
            AxumResponse::new(Body::from(media.clone())),
            partial_response("bytes 0-175/9437184", media.clone()),
        ]);
        for (method, range, status, header, length, body) in [
            (Method::GET, None, StatusCode::OK, None, 48, &media[..48]),
            (
                Method::GET,
                Some("bytes=0-"),
                StatusCode::PARTIAL_CONTENT,
                Some("bytes 0-47/48"),
                48,
                &media[..48],
            ),
            (
                Method::GET,
                Some("bytes=40-100"),
                StatusCode::PARTIAL_CONTENT,
                Some("bytes 40-47/48"),
                8,
                &media[40..48],
            ),
            (Method::HEAD, None, StatusCode::OK, None, 48, &[]),
            (
                Method::HEAD,
                Some("bytes=0-15"),
                StatusCode::PARTIAL_CONTENT,
                Some("bytes 0-15/48"),
                16,
                &[],
            ),
            (
                Method::GET,
                Some("bytes=48-"),
                StatusCode::RANGE_NOT_SATISFIABLE,
                Some("bytes */48"),
                0,
                &[],
            ),
        ] {
            let content = cloud.proxy_content("video", method, range).await.unwrap();
            assert_media_response(content, status, header, length, body).await;
        }
        assert_eq!(mock.media_ranges.lock().unwrap().len(), 8);
        server.abort();
    }

    #[tokio::test]
    async fn 小范围流提前结束报告短读() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        mock.responses.lock().unwrap().extend([
            full_probe(Vec::new()),
            partial_response("bytes 2-5/9437184", "23"),
        ]);
        let content = cloud
            .proxy_content("video", Method::GET, Some("bytes=2-5"))
            .await
            .unwrap();
        let CloudContentResponse::Streamed { mut stream, .. } = content else {
            panic!("应按实际长度转发")
        };
        assert_eq!(&stream.next().await.unwrap().unwrap()[..], b"23");
        assert_eq!(
            stream.next().await.unwrap().unwrap_err().kind(),
            io::ErrorKind::UnexpectedEof
        );
        server.abort();
    }

    #[tokio::test]
    async fn 全局分片预算覆盖乱序缓冲并在断连取消和失败后归还() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        cloud.resolve_download_url("video", false).await.unwrap();
        let budget = &cloud.inner.chunk_semaphore;
        assert_eq!(budget.available_permits(), 12);
        let open = |end| {
            let CloudContentResponse::Streamed { stream, .. } = cloud.parallel_content_response(
                "video",
                SanitizedRange::Partial { start: 0, end },
                9 * 1024 * 1024,
                None,
            ) else {
                panic!("应返回并发分片流")
            };
            stream
        };
        // 六路首片阻塞，后片只有一个字节，先下载完成也不能提前归还许可。
        *mock.stalled_range.lock().unwrap() = Some("bytes=0-4194303".into());
        let mut slow = (0..6)
            .map(|_| open(PARALLEL_STREAM_CHUNK_BYTES))
            .collect::<Vec<_>>();
        let mut queued = open(3);
        let blocked = async {
            let stalled = join_all(slow.iter_mut().map(|stream| async move {
                stream.next().await;
                panic!("首片阻塞时不能交付后片");
            }));
            tokio::select! {
                biased;
                _ = stalled => unreachable!(),
                _ = queued.next() => panic!("第十三片不能越过预算"),
            }
        };
        assert!(
            tokio::time::timeout(Duration::from_millis(500), blocked)
                .await
                .is_err()
        );
        assert_eq!(mock.media_ranges.lock().unwrap().len(), 12);
        assert_eq!(budget.available_permits(), 0);
        drop(slow.pop());
        let chunk = tokio::time::timeout(Duration::from_secs(3), queued.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(&chunk[..], b"0123");
        assert_eq!(budget.available_permits(), 2);
        drop(slow);
        assert_eq!(budget.available_permits(), 12);

        mock.responses
            .lock()
            .unwrap()
            .push_back(partial_response("bytes 1-4/9437184", "1234"));
        assert!(open(3).next().await.unwrap().is_err());
        assert_eq!(budget.available_permits(), 12);
        server.abort();
    }

    #[tokio::test]
    async fn 大视频_range_首段零缓冲直出后无缝衔接并发分片() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;

        let content = cloud
            .proxy_content("video", Method::GET, Some("bytes=0-9437183"))
            .await
            .unwrap();
        let (mut stream, status, length, content_range) = match content {
            CloudContentResponse::Streamed {
                stream,
                status,
                content_length,
                content_range,
                ..
            } => (stream, status, content_length, content_range),
            _ => panic!("大 Range 应启用流式并发分片"),
        };
        let mut received = 0usize;
        while let Some(chunk) = stream.next().await {
            received += chunk.unwrap().len();
        }

        assert_eq!(status, StatusCode::PARTIAL_CONTENT);
        assert_eq!(length, 9 * 1024 * 1024);
        assert_eq!(content_range.as_deref(), Some("bytes 0-9437183/9437184"));
        assert_eq!(received, 9 * 1024 * 1024);
        let ranges = mock.media_ranges.lock().unwrap();
        assert_eq!(ranges[0], "bytes=0-262143");
        assert!(ranges.contains(&"bytes=262144-4456447".to_owned()));
        assert!(ranges.contains(&"bytes=4456448-8650751".to_owned()));
        assert!(ranges.contains(&"bytes=8650752-9437183".to_owned()));
        server.abort();
    }

    #[tokio::test]
    async fn 大视频首段未读完即断开时不触发后续并发分片() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;

        let content = cloud
            .proxy_content("video", Method::GET, Some("bytes=0-9437183"))
            .await
            .unwrap();
        let mut stream = match content {
            CloudContentResponse::Streamed { stream, .. } => stream,
            _ => panic!("大 Range 应返回流式响应"),
        };
        let first = stream.next().await.unwrap().unwrap();
        assert!(!first.is_empty());
        // 模拟尾部 moov 探测或 preload=metadata 读完开头后立刻断开连接。
        drop(stream);
        tokio::time::sleep(Duration::from_millis(20)).await;

        let ranges = mock.media_ranges.lock().unwrap();
        // 首次冷启动包含一次 256 KiB MP4 探测与一次 256 KiB 首段直出，绝不触发后续 4 MiB 并发分片。
        assert_eq!(
            *ranges,
            vec!["bytes=0-262143".to_owned(), "bytes=0-262143".to_owned()]
        );
        server.abort();
    }

    #[tokio::test]
    async fn 目录缺失有效长度的_mp4_拒绝绕过裁剪直接转发() {
        let (mock, server) = start_mock_quark().await;
        let directory = tempdir().unwrap();
        let cloud = mock_cloud(&mock, &directory.path().join("cookie.txt")).await;
        cloud
            .publish_catalog(vec![QuarkMediaEntry {
                scope: QuarkCatalogScope::Cloud,
                folder_path: String::new(),
                item: CloudMediaItem {
                    id: "video".to_owned(),
                    file_name: "VID_20261219_164417.mp4".to_owned(),
                    size_bytes: 0,
                    modified_at: 1_700_000_000,
                    kind: CloudMediaKind::Video,
                },
                thumbnail_source: None,
            }])
            .await;
        mock.responses
            .lock()
            .unwrap()
            .push_back(AxumResponse::new(Body::from(huawei_mp4())));

        assert!(matches!(
            cloud.proxy_content("video", Method::GET, None).await,
            Err(QuarkCloudError::Unavailable)
        ));
        assert!(matches!(
            cloud.edge_lease("video", false).await,
            Err(QuarkCloudError::Unavailable)
        ));
        assert!(matches!(
            cloud.android_lease("video", false).await,
            Err(QuarkCloudError::Unavailable)
        ));
        assert!(mock.media_ranges.lock().unwrap().is_empty());
        server.abort();
    }
}
