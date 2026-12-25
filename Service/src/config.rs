use std::{env, net::SocketAddr, path::PathBuf, time::Duration};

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
    pub update_dir: PathBuf,
}

impl AppConfig {
    /// 从环境变量读取配置，未设置时使用适合本地开发的默认值。
    pub fn from_env() -> Result<Self> {
        let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        let bind_addr = env::var("BOBO_BIND")
            .unwrap_or_else(|_| "0.0.0.0:8080".to_owned())
            .parse::<SocketAddr>()
            .context("BOBO_BIND 不是有效的监听地址")?;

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
        let update_dir =
            env_path("BOBO_UPDATE_DIR").unwrap_or_else(|| manifest_dir.join("updates"));
        let config = Self {
            bind_addr,
            database_path,
            initial_username,
            initial_password,
            session_ttl,
            cors_origins,
            update_dir,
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
        if !self.update_dir.is_dir() {
            bail!(
                "升级包目录不存在或不是文件夹：{}",
                self.update_dir.display()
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
