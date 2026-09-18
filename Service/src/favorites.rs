use anyhow::{Context, Result};
use rusqlite::params;
use serde::{Deserialize, Serialize};

use crate::auth::{AuthService, open_connection, unix_timestamp};

/// 收藏保存稳定资源标识，不持久化网盘临时地址或认证信息。
#[derive(Clone, Copy, Debug, Deserialize, Serialize, Eq, PartialEq)]
#[serde(rename_all = "snake_case")]
pub enum FavoriteCategory {
    EarlyLearning,
    CloudVideo,
    CloudPhoto,
}

impl FavoriteCategory {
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

pub const SCHEMA: &str = "CREATE TABLE IF NOT EXISTS favorites (
    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    category TEXT NOT NULL CHECK(category IN ('early_learning', 'cloud_video', 'cloud_photo')),
    source TEXT NOT NULL CHECK(source IN ('local', 'quark', 'baidu')),
    media_id TEXT NOT NULL,
    title TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY(user_id, category, source, media_id)
);
CREATE INDEX IF NOT EXISTS idx_favorites_user_created ON favorites(user_id, created_at DESC);";

impl AuthService {
    pub async fn list_favorites(&self, user_id: i64) -> Result<Vec<FavoriteRecord>> {
        let path = self.database_path.clone();
        tokio::task::spawn_blocking(move || {
            let connection = open_connection(&path)?;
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
        .context("读取收藏任务异常退出")?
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
        let path = self.database_path.clone();
        tokio::task::spawn_blocking(move || {
            let connection = open_connection(&path)?;
            if let Some(title) = title {
                connection.execute(
                    "INSERT INTO favorites(user_id, category, source, media_id, title, created_at)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                     ON CONFLICT(user_id, category, source, media_id) DO UPDATE SET title = excluded.title",
                    params![user_id, category.as_str(), source, media_id, title, unix_timestamp()?],
                )?;
            } else {
                connection.execute(
                    "DELETE FROM favorites WHERE user_id = ?1 AND category = ?2 AND source = ?3 AND media_id = ?4",
                    params![user_id, category.as_str(), source, media_id],
                )?;
            }
            Ok(())
        })
        .await
        .context("更新收藏任务异常退出")?
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
        assert_eq!(
            restored.list_favorites(2).await.unwrap()[0].title,
            "另一个用户"
        );
    }
}
