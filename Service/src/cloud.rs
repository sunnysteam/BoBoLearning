use std::{io, pin::Pin, sync::Arc};

use anyhow::Result;
use axum::{body::Bytes, http::HeaderMap};
use futures_util::Stream;
use reqwest::{Method, Response, Url};

use crate::quark::{CatalogSnapshot, QuarkCatalogScope, QuarkCloud, QuarkCloudError};

/// 云端媒体类型。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum CloudMediaKind {
    Video,
    Photo,
}

impl CloudMediaKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Video => "video",
            Self::Photo => "photo",
        }
    }
}

/// 隐去上游实现细节后的云端媒体条目。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct CloudMediaItem {
    pub id: String,
    pub file_name: String,
    pub size_bytes: i64,
    pub modified_at: i64,
    pub kind: CloudMediaKind,
}

pub(crate) struct PreparedCloudMediaEntry {
    pub item: CloudMediaItem,
    pub display_name: String,
}

pub(crate) struct PreparedEarlyLearningVideo {
    pub item: CloudMediaItem,
    pub title: String,
    pub folder_path: String,
}

#[derive(Clone, Copy, Default)]
pub struct ConditionalHeaders<'a> {
    pub if_none_match: Option<&'a str>,
    pub if_modified_since: Option<&'a str>,
}

/// 云端内容代理直接转发上游响应或按顺序输出并发分片。
pub enum CloudContentResponse {
    Upstream {
        response: Response,
        status_override: Option<reqwest::StatusCode>,
    },
    Streamed {
        stream: Pin<Box<dyn Stream<Item = io::Result<Bytes>> + Send>>,
        status: reqwest::StatusCode,
        content_length: u64,
        content_range: Option<String>,
        content_type: Option<String>,
    },
}

/// 边缘节点单次访问夸克媒体 CDN 所需的最小租约。
pub struct CloudEdgeLease {
    pub url: Url,
    pub puus: String,
    pub playable_size: u64,
}

/// Android 客户端直连租约，不进入 Web 或边缘节点响应。
pub struct CloudAndroidLease {
    pub url: Url,
    pub puus: String,
    pub playable_size: u64,
}

/// 当前启用的单一云端媒体来源。
#[derive(Clone)]
pub enum CloudSource {
    Quark(QuarkCloud),
}

/// 不包含上游 URL 或凭据的安全错误。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum CloudSourceError {
    Quark(QuarkCloudError),
}

impl CloudSource {
    /// 从环境变量初始化夸克网盘。
    pub async fn from_env() -> Result<Option<Self>> {
        let cloud = QuarkCloud::from_env().await?;
        Ok(cloud.map(Self::Quark))
    }

    pub fn provider_name(&self) -> &'static str {
        match self {
            Self::Quark(_) => "夸克网盘",
        }
    }

    pub fn root_path(&self) -> &str {
        match self {
            Self::Quark(cloud) => cloud.root_path(),
        }
    }

    pub fn early_learning_path(&self) -> &str {
        match self {
            Self::Quark(cloud) => cloud.early_learning_path(),
        }
    }

    pub fn supports_safe_direct(&self) -> bool {
        match self {
            Self::Quark(cloud) => cloud.supports_edge_direct(),
        }
    }

    pub fn supports_edge_direct(&self) -> bool {
        matches!(self, Self::Quark(cloud) if cloud.supports_edge_direct())
    }

    pub fn prewarm_edge_lease(&self, id: String) {
        match self {
            Self::Quark(cloud) => cloud.prewarm_edge_lease(id),
        }
    }

    pub fn supports_android_direct(&self) -> bool {
        matches!(self, Self::Quark(_))
    }

    pub(crate) async fn catalog_snapshot(
        &self,
    ) -> Result<(&str, Arc<CatalogSnapshot>), CloudSourceError> {
        match self {
            Self::Quark(cloud) => cloud
                .catalog_snapshot()
                .await
                .map_err(CloudSourceError::Quark),
        }
    }

    pub(crate) async fn catalog_snapshot_swr(
        &self,
    ) -> Result<(&str, Arc<CatalogSnapshot>), CloudSourceError> {
        match self {
            Self::Quark(cloud) => cloud
                .catalog_snapshot_swr()
                .await
                .map(|snapshot| (cloud.etag_boot_nonce(), snapshot))
                .map_err(CloudSourceError::Quark),
        }
    }

    pub async fn find_media(
        &self,
        kind: CloudMediaKind,
        id: &str,
    ) -> std::result::Result<Option<CloudMediaItem>, CloudSourceError> {
        match self {
            Self::Quark(cloud) => cloud
                .find_media(kind, id)
                .await
                .map_err(CloudSourceError::Quark),
        }
    }

    pub async fn find_early_learning_video(
        &self,
        id: &str,
    ) -> Result<Option<PreparedEarlyLearningVideo>, CloudSourceError> {
        let (_, catalog) = self.catalog_snapshot().await?;
        Ok(catalog
            .find(id, QuarkCatalogScope::EarlyLearning, CloudMediaKind::Video)
            .map(|entry| entry.early_learning_video()))
    }

    pub async fn proxy_thumbnail(
        &self,
        id: &str,
        method: Method,
        conditional: ConditionalHeaders<'_>,
    ) -> std::result::Result<Response, CloudSourceError> {
        match self {
            Self::Quark(cloud) => cloud
                .proxy_thumbnail(id, method, conditional)
                .await
                .map_err(CloudSourceError::Quark),
        }
    }

    pub async fn proxy_content(
        &self,
        id: &str,
        method: Method,
        range: Option<&str>,
    ) -> std::result::Result<CloudContentResponse, CloudSourceError> {
        match self {
            Self::Quark(cloud) => cloud
                .proxy_content(id, method, range)
                .await
                .map_err(CloudSourceError::Quark),
        }
    }

    /// 只有不会暴露长期凭据的来源才返回客户端可跟随的安全直链。
    pub async fn direct_content_url(
        &self,
        id: &str,
    ) -> std::result::Result<Option<Url>, CloudSourceError> {
        match self {
            Self::Quark(cloud) => cloud
                .edge_content_url(id)
                .await
                .map_err(CloudSourceError::Quark),
        }
    }

    pub fn verify_edge_resolve_request(
        &self,
        id: &str,
        expires: u64,
        ticket: &str,
        force_refresh: bool,
        headers: &HeaderMap,
    ) -> bool {
        match self {
            Self::Quark(cloud) => {
                cloud.verify_edge_resolve_request(id, expires, ticket, force_refresh, headers)
            }
        }
    }

    pub async fn edge_lease(
        &self,
        id: &str,
        force_refresh: bool,
    ) -> std::result::Result<Option<CloudEdgeLease>, CloudSourceError> {
        match self {
            Self::Quark(cloud) => cloud
                .edge_lease(id, force_refresh)
                .await
                .map(|lease| {
                    Some(CloudEdgeLease {
                        url: lease.url,
                        puus: lease.puus,
                        playable_size: lease.playable_size,
                    })
                })
                .map_err(CloudSourceError::Quark),
        }
    }

    pub async fn android_lease(
        &self,
        id: &str,
        force_refresh: bool,
    ) -> std::result::Result<Option<CloudAndroidLease>, CloudSourceError> {
        match self {
            Self::Quark(cloud) => cloud
                .android_lease(id, force_refresh)
                .await
                .map(|lease| {
                    Some(CloudAndroidLease {
                        url: lease.url,
                        puus: lease.puus,
                        playable_size: lease.playable_size,
                    })
                })
                .map_err(CloudSourceError::Quark),
        }
    }
}
