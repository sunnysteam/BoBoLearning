use std::collections::HashMap;

use anyhow::{Context, Result};
use rusqlite::params;
use serde::{Deserialize, Serialize};
use std::sync::atomic::Ordering;

use crate::{
    auth::{AuthService, unix_timestamp},
    cloud::{CloudMediaKind, CloudSource, CloudSourceError},
    quark::QuarkCatalogScope,
};

/// 收藏保存稳定资源标识，不持久化网盘临时地址或认证信息。
#[derive(Clone, Copy, Debug, Deserialize, Serialize, Eq, PartialEq)]
#[serde(rename_all = "snake_case")]
pub enum FavoriteCategory {
    EarlyLearning,
    CloudVideo,
    CloudPhoto,
}

impl FavoriteCategory {
    pub fn media_target(self) -> (QuarkCatalogScope, CloudMediaKind) {
        match self {
            Self::EarlyLearning => (QuarkCatalogScope::EarlyLearning, CloudMediaKind::Video),
            Self::CloudVideo => (QuarkCatalogScope::Cloud, CloudMediaKind::Video),
            Self::CloudPhoto => (QuarkCatalogScope::Cloud, CloudMediaKind::Photo),
        }
    }

    pub async fn find_title(
        self,
        cloud: &CloudSource,
        id: &str,
    ) -> Result<Option<String>, CloudSourceError> {
        match self.media_target() {
            (QuarkCatalogScope::EarlyLearning, _) => Ok(cloud
                .find_early_learning_video(id)
                .await?
                .map(|entry| entry.title)),
            (QuarkCatalogScope::Cloud, kind) => {
                Ok(cloud.find_media(kind, id).await?.map(|item| item.file_name))
            }
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::EarlyLearning => "early_learning",
            Self::CloudVideo => "cloud_video",
            Self::CloudPhoto => "cloud_photo",
        }
    }
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FavoriteRecord {
    pub category: FavoriteCategory,
    pub source: String,
    pub media_id: String,
    pub title: String,
    pub created_at: i64,
}

/// 列表页使用的聚合互动数据；计数覆盖全部用户。
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct MediaEngagementCounts {
    pub favorite_count: i64,
    pub comment_count: i64,
}

pub const SCHEMA: &str = "CREATE TABLE IF NOT EXISTS favorites (
    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    category TEXT NOT NULL CHECK(category IN ('early_learning', 'cloud_video', 'cloud_photo')),
    source TEXT NOT NULL CHECK(source IN ('local', 'quark')),
    media_id TEXT NOT NULL,
    title TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY(user_id, category, source, media_id)
);
CREATE INDEX IF NOT EXISTS idx_favorites_user_created ON favorites(user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_favorites_media ON favorites(category, source, media_id);";

impl AuthService {
    /// 一次读取某一分类与来源下的全部互动计数，避免媒体列表产生 N+1 查询。
    pub async fn media_engagement_counts(
        &self,
        category: FavoriteCategory,
        source: &str,
    ) -> Result<HashMap<String, MediaEngagementCounts>> {
        let category = category.as_str().to_owned();
        let source = source.to_owned();
        self.with_connection("读取媒体互动计数", move |connection| {
            let mut query = connection.prepare(
                "SELECT media_id, SUM(favorite_count), SUM(comment_count)
                 FROM (
                   SELECT media_id, COUNT(*) AS favorite_count, 0 AS comment_count
                   FROM favorites WHERE category=?1 AND source=?2 GROUP BY media_id
                   UNION ALL
                   SELECT media_id, 0 AS favorite_count, COUNT(*) AS comment_count
                   FROM comments WHERE category=?1 AND source=?2 GROUP BY media_id
                 ) GROUP BY media_id",
            )?;
            let rows = query.query_map(params![category, source], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    MediaEngagementCounts {
                        favorite_count: row.get(1)?,
                        comment_count: row.get(2)?,
                    },
                ))
            })?;
            rows.collect::<rusqlite::Result<HashMap<_, _>>>()
                .context("读取媒体互动计数失败")
        })
        .await
    }

    pub async fn list_favorites(&self, user_id: i64) -> Result<Vec<FavoriteRecord>> {
        self.with_connection("读取收藏", move |connection| {
            let mut query = connection.prepare(
                "SELECT category, source, media_id, title, created_at FROM favorites
                 WHERE user_id = ?1 ORDER BY created_at DESC, rowid DESC",
            )?;
            let rows = query.query_map([user_id], |row| {
                let category: String = row.get(0)?;
                let category = match category.as_str() {
                    "early_learning" => FavoriteCategory::EarlyLearning,
                    "cloud_video" => FavoriteCategory::CloudVideo,
                    "cloud_photo" => FavoriteCategory::CloudPhoto,
                    _ => return Err(rusqlite::Error::InvalidQuery),
                };
                Ok(FavoriteRecord {
                    category,
                    source: row.get(1)?,
                    media_id: row.get(2)?,
                    title: row.get(3)?,
                    created_at: row.get(4)?,
                })
            })?;
            rows.collect::<rusqlite::Result<Vec<_>>>()
                .context("读取收藏失败")
        })
        .await
    }

    /// 明确设为收藏或取消，重试相同请求不会重复插入或反转状态。
    pub async fn set_favorite(
        &self,
        user_id: i64,
        category: FavoriteCategory,
        source: String,
        media_id: String,
        title: Option<String>,
    ) -> Result<()> {
        let version = self.engagement_version.clone();
        self.with_connection("更新收藏", move |connection| {
            let affected = if let Some(title) = title {
                let transaction = connection.transaction()?;
                let inserted = transaction.execute(
                    "INSERT INTO favorites(user_id, category, source, media_id, title, created_at)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                     ON CONFLICT(user_id, category, source, media_id) DO NOTHING",
                    params![user_id, category.as_str(), source, media_id, title, unix_timestamp()?],
                )?;
                if inserted == 0 {
                    transaction.execute(
                        "UPDATE favorites SET title = ?5
                         WHERE user_id = ?1 AND category = ?2 AND source = ?3 AND media_id = ?4 AND title IS NOT ?5",
                        params![user_id, category.as_str(), source, media_id, title],
                    )?;
                }
                transaction.commit()?;
                inserted
            } else {
                connection.execute(
                    "DELETE FROM favorites WHERE user_id = ?1 AND category = ?2 AND source = ?3 AND media_id = ?4",
                    params![user_id, category.as_str(), source, media_id],
                )?
            };
            if affected > 0 {
                version.fetch_add(1, Ordering::AcqRel);
            }
            Ok(())
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::auth::open_connection;

    #[tokio::test]
    async fn 收藏按账号分类来源隔离且幂等持久化() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("users.db");
        let service = AuthService::for_tests(path.clone());
        let connection = open_connection(&path).unwrap();
        connection
            .execute(
                "INSERT INTO users(username,password_hash,created_at) VALUES ('other','hash',0)",
                [],
            )
            .unwrap();
        for category in [
            FavoriteCategory::EarlyLearning,
            FavoriteCategory::CloudVideo,
            FavoriteCategory::CloudPhoto,
        ] {
            for _ in 0..2 {
                service
                    .set_favorite(
                        1,
                        category,
                        "local".into(),
                        "same-id".into(),
                        Some("内容".into()),
                    )
                    .await
                    .unwrap();
            }
        }
        service
            .set_favorite(
                2,
                FavoriteCategory::CloudPhoto,
                "quark".into(),
                "same-id".into(),
                Some("另一个用户".into()),
            )
            .await
            .unwrap();
        assert_eq!(service.list_favorites(1).await.unwrap().len(), 3);
        assert_eq!(service.list_favorites(2).await.unwrap().len(), 1);
        let version = service.engagement_version();
        service
            .set_favorite(
                2,
                FavoriteCategory::CloudPhoto,
                "quark".into(),
                "same-id".into(),
                Some("新标题".into()),
            )
            .await
            .unwrap();
        assert_eq!(service.engagement_version(), version);
        for _ in 0..2 {
            service
                .set_favorite(
                    1,
                    FavoriteCategory::CloudPhoto,
                    "local".into(),
                    "same-id".into(),
                    None,
                )
                .await
                .unwrap();
        }
        let restored = AuthService::for_tests(path);
        assert_eq!(restored.list_favorites(1).await.unwrap().len(), 2);
        assert_eq!(restored.list_favorites(2).await.unwrap()[0].title, "新标题");
    }

    #[tokio::test]
    async fn 互动计数按分类来源聚合全部用户() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("users.db");
        let service = AuthService::for_tests(path.clone());
        let connection = open_connection(&path).unwrap();
        connection
            .execute(
                "INSERT INTO users(username,password_hash,created_at) VALUES ('other','hash',0)",
                [],
            )
            .unwrap();
        for user_id in [1, 2] {
            connection
                .execute(
                    "INSERT INTO favorites(user_id,category,source,media_id,title,created_at)
                     VALUES (?1,'cloud_video','quark','video-1','视频',0)",
                    [user_id],
                )
                .unwrap();
        }
        connection
            .execute(
                "INSERT INTO comments(user_id,category,source,media_id,content,request_id,created_at)
                 VALUES (1,'cloud_video','quark','video-1','好看','request-1',0),
                        (2,'cloud_video','quark','video-1','一起看','request-2',0)",
                [],
            )
            .unwrap();

        let counts = service
            .media_engagement_counts(FavoriteCategory::CloudVideo, "quark")
            .await
            .unwrap();
        assert_eq!(
            counts["video-1"],
            MediaEngagementCounts {
                favorite_count: 2,
                comment_count: 2,
            }
        );
        assert!(
            service
                .media_engagement_counts(FavoriteCategory::CloudPhoto, "quark")
                .await
                .unwrap()
                .is_empty()
        );
    }
}
