mod api;
mod auth;
mod cloud;
mod comments;
mod config;
mod edge;
mod favorites;
mod quark;
mod update;

use std::process::ExitCode;

use anyhow::{Context, Result, bail};
use api::{AppState, build_router};
use auth::AuthService;
use axum::http::HeaderValue;
use cloud::CloudSource;
use config::AppConfig;
use tracing::{error, info};
use tracing_subscriber::EnvFilter;

#[tokio::main]
async fn main() -> ExitCode {
    init_tracing();
    match run().await {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            error!("服务运行失败：{error:#}");
            ExitCode::FAILURE
        }
    }
}

async fn run() -> Result<()> {
    if std::env::args_os().nth(1).is_some() {
        bail!("不支持启动参数");
    }

    let config = AppConfig::from_env()?;
    let auth = AuthService::initialize(
        config.database_path.clone(),
        config.initial_username.clone(),
        config.initial_password.clone(),
        config.session_ttl,
    )
    .await?;
    let cors_origins = config
        .cors_origins
        .iter()
        .map(|origin| {
            HeaderValue::from_str(origin)
                .with_context(|| format!("BOBO_CORS_ORIGINS 包含无效来源：{origin}"))
        })
        .collect::<Result<Vec<_>>>()?;
    let cloud = CloudSource::from_env().await?;
    if let Some(source) = &cloud {
        info!(
            "{}内容已启用：root_path={}，early_learning_path={}",
            source.provider_name(),
            source.root_path(),
            source.early_learning_path()
        );
    } else {
        info!("夸克网盘未启用");
    }
    let app = build_router(AppState {
        update_dir: config.update_dir.clone(),
        cloud,
        auth,
        cors_origins,
    });
    let listener = tokio::net::TcpListener::bind(config.bind_addr)
        .await
        .with_context(|| format!("无法监听地址 {}", config.bind_addr))?;
    info!(
        "菠萝乐园服务已启动：http://{}，用户数据库={}，升级包目录={}",
        config.bind_addr,
        config.database_path.display(),
        config.update_dir.display()
    );

    axum::serve(listener, app)
        .with_graceful_shutdown(async move {
            shutdown_signal().await;
            info!("收到停止信号，正在安全关闭服务");
        })
        .await
        .context("HTTP 服务异常退出")?;
    info!("菠萝乐园服务已停止");
    Ok(())
}

fn init_tracing() {
    let filter = EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| EnvFilter::new("bobo_learning_service=info"));
    tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_target(false)
        .compact()
        .init();
}

async fn shutdown_signal() {
    let ctrl_c = async {
        if let Err(error) = tokio::signal::ctrl_c().await {
            error!("监听 Ctrl+C 失败：{error}");
        }
    };

    #[cfg(unix)]
    let terminate = async {
        use tokio::signal::unix::{SignalKind, signal};
        match signal(SignalKind::terminate()) {
            Ok(mut stream) => {
                stream.recv().await;
            }
            Err(error) => {
                error!("监听 SIGTERM 失败：{error}");
                std::future::pending::<()>().await;
            }
        }
    };

    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    tokio::select! {
        () = ctrl_c => {}
        () = terminate => {}
    }
}
