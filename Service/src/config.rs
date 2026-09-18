use std::{
    env,
    ffi::OsString,
    fs,
    net::SocketAddr,
    path::{Path, PathBuf},
    time::Duration,
};

use anyhow::{Context, Result, bail};

/// 服务运行配置。
#[derive(Clone)]
pub struct AppConfig {
    pub bind_addr: SocketAddr,
    pub database_path: PathBuf,
    pub initial_username: String,
    pub initial_password: String,
    pub session_ttl: Duration,
    pub cors_origins: Vec<String>,
    pub media_dir: PathBuf,
    pub cover_cache_dir: PathBuf,
    pub hls_cache_dir: PathBuf,
    pub update_dir: PathBuf,
    pub default_cover_path: PathBuf,
    pub ffmpeg_bin: OsString,
    pub cover_capture_seconds: u64,
    pub hls_prewarm_limit: usize,
    pub scan_debounce: Duration,
    pub scan_interval: Option<Duration>,
}

impl AppConfig {
    /// 从环境变量读取配置，未设置时使用适合本地开发的默认值。
    pub fn from_env() -> Result<Self> {
        let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        let bind_addr = env::var("BOBO_BIND")
            .unwrap_or_else(|_| "0.0.0.0:8080".to_owned())
            .parse::<SocketAddr>()
            .context("BOBO_BIND 不是有效的监听地址")?;

        let media_dir = env_path("BOBO_MEDIA_DIR").unwrap_or_else(|| manifest_dir.join("media"));
        let database_path =
            env_path("BOBO_DATABASE_PATH").unwrap_or_else(|| manifest_dir.join("data/bobo.db"));
        let initial_username = env::var("BOBO_INITIAL_USERNAME")
            .unwrap_or_else(|_| "yxb".to_owned())
            .trim()
            .to_owned();
        let initial_password = env::var("BOBO_INITIAL_PASSWORD")
            .context("缺少 BOBO_INITIAL_PASSWORD，无法初始化用户访问")?;
        let session_days = parse_u64_env("BOBO_SESSION_DAYS", 180)?;
        if session_days == 0 {
            bail!("BOBO_SESSION_DAYS 必须大于 0");
        }
        let session_ttl = Duration::from_secs(
            session_days
                .checked_mul(24 * 60 * 60)
                .context("BOBO_SESSION_DAYS 超出支持范围")?,
        );
        let cors_origins = env::var("BOBO_CORS_ORIGINS")
            .unwrap_or_else(|_| "http://localhost:5170,http://127.0.0.1:5170".to_owned())
            .split(',')
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(str::to_owned)
            .collect::<Vec<_>>();
        let cover_cache_dir =
            env_path("BOBO_COVER_CACHE_DIR").unwrap_or_else(|| manifest_dir.join("cover-cache"));
        let hls_cache_dir =
            env_path("BOBO_HLS_CACHE_DIR").unwrap_or_else(|| manifest_dir.join("hls-cache"));
        let update_dir =
            env_path("BOBO_UPDATE_DIR").unwrap_or_else(|| manifest_dir.join("updates"));
        let default_cover_path = env_path("BOBO_DEFAULT_COVER_PATH")
            .unwrap_or_else(|| manifest_dir.join("assets").join("default-cover.png"));
        let ffmpeg_bin = env::var_os("BOBO_FFMPEG_BIN")
            .filter(|value| !value.is_empty())
            .unwrap_or_else(|| OsString::from("ffmpeg"));
        let cover_capture_seconds = parse_u64_env("BOBO_COVER_CAPTURE_SECS", 3)?;
        let hls_prewarm_limit = usize::try_from(parse_u64_env("BOBO_HLS_PREWARM_LIMIT", 4)?)
            .context("BOBO_HLS_PREWARM_LIMIT 超出当前平台支持范围")?;

        let debounce_ms = parse_u64_env("BOBO_SCAN_DEBOUNCE_MS", 1_500)?;
        if debounce_ms == 0 {
            bail!("BOBO_SCAN_DEBOUNCE_MS 必须大于 0");
        }

        let interval_secs = parse_u64_env("BOBO_SCAN_INTERVAL_SECS", 10)?;
        let scan_interval = (interval_secs > 0).then(|| Duration::from_secs(interval_secs));

        let config = Self {
            bind_addr,
            database_path,
            initial_username,
            initial_password,
            session_ttl,
            cors_origins,
            media_dir,
            cover_cache_dir,
            hls_cache_dir,
            update_dir,
            default_cover_path,
            ffmpeg_bin,
            cover_capture_seconds,
            hls_prewarm_limit,
            scan_debounce: Duration::from_millis(debounce_ms),
            scan_interval,
        };
        config.validate()?;
        Ok(config)
    }

    fn validate(&self) -> Result<()> {
        if self.initial_username.is_empty() {
            bail!("BOBO_INITIAL_USERNAME 不能为空");
        }
        if self.initial_password.is_empty() {
            bail!("BOBO_INITIAL_PASSWORD 不能为空");
        }
        if self.database_path.file_name().is_none() {
            bail!(
                "用户数据库路径必须包含文件名：{}",
                self.database_path.display()
            );
        }
        if self.cors_origins.is_empty() {
            bail!("BOBO_CORS_ORIGINS 至少需要配置一个来源");
        }
        if !self.media_dir.is_dir() {
            bail!("媒体目录不存在或不是文件夹：{}", self.media_dir.display());
        }
        if !self.update_dir.is_dir() {
            bail!(
                "升级包目录不存在或不是文件夹：{}",
                self.update_dir.display()
            );
        }

        fs::create_dir_all(&self.cover_cache_dir).with_context(|| {
            format!(
                "无法创建自动封面缓存目录：{}",
                self.cover_cache_dir.display()
            )
        })?;
        if !self.cover_cache_dir.is_dir() {
            bail!(
                "自动封面缓存路径不是文件夹：{}",
                self.cover_cache_dir.display()
            );
        }
        fs::create_dir_all(&self.hls_cache_dir)
            .with_context(|| format!("无法创建 HLS 缓存目录：{}", self.hls_cache_dir.display()))?;
        if !self.hls_cache_dir.is_dir() {
            bail!("HLS 缓存路径不是文件夹：{}", self.hls_cache_dir.display());
        }
        if !self.default_cover_path.is_file() {
            bail!(
                "默认封面不存在或不是文件：{}",
                self.default_cover_path.display()
            );
        }
        Ok(())
    }
}

fn env_path(name: &str) -> Option<PathBuf> {
    env::var_os(name)
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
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

/// 将路径转换为便于日志展示的规范文本。
#[allow(dead_code)]
pub fn display_path(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}
