use anyhow::Result;
use axum::{
    Extension, Json,
    extract::{Query, State},
    http::{StatusCode, header::CACHE_CONTROL},
    response::{IntoResponse, Response},
};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};
use std::sync::atomic::Ordering;

use crate::{
    api::{AppState, RequestSession, cloud_source_key, error_response},
    auth::{AuthService, unix_timestamp},
    cloud::CloudMediaKind,
    favorites::FavoriteCategory,
};

/// 评论只记录稳定资源键；回复必须属于同一资源，昵称读取账号当前值。
pub const SCHEMA: &str = "CREATE TABLE IF NOT EXISTS comments (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    user_id INTEGER NOT NULL REFERENCES users(id),
    category TEXT NOT NULL CHECK(category IN ('early_learning','cloud_video','cloud_photo')),
    source TEXT NOT NULL CHECK(source IN ('local', 'quark')),
    media_id TEXT NOT NULL,
    parent_id INTEGER REFERENCES comments(id),
    content TEXT NOT NULL CHECK(length(content) BETWEEN 1 AND 500),
    request_id TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    UNIQUE(user_id, request_id)
);
CREATE INDEX IF NOT EXISTS idx_comments_media ON comments(category,source,media_id,id DESC);";

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct CommentQuery {
    category: FavoriteCategory,
    source: String,
    media_id: String,
}

impl CommentQuery {
    fn valid(&self) -> bool {
        let source_valid = match self.category {
            FavoriteCategory::EarlyLearning => self.source == "local",
            _ => self.source == "quark",
        };
        source_valid
            && !self.media_id.is_empty()
            && self.media_id.len() <= 128
            && self
                .media_id
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_')
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct CreateComment {
    category: FavoriteCategory,
    source: String,
    media_id: String,
    content: String,
    parent_id: Option<i64>,
    request_id: String,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Comment {
    id: i64,
    nickname: String,
    content: String,
    created_at: i64,
    parent_id: Option<i64>,
    reply_to_nickname: Option<String>,
    reply_to_content: Option<String>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CommentPage {
    items: Vec<Comment>,
    total: i64,
}

const SELECT: &str =
    "SELECT c.id, COALESCE(NULLIF(u.nickname,''),u.username), c.content, c.created_at,
    c.parent_id, COALESCE(NULLIF(pu.nickname,''),pu.username), p.content
    FROM comments c JOIN users u ON u.id=c.user_id
    LEFT JOIN comments p ON p.id=c.parent_id LEFT JOIN users pu ON pu.id=p.user_id";

fn read_comment(row: &rusqlite::Row<'_>) -> rusqlite::Result<Comment> {
    Ok(Comment {
        id: row.get(0)?,
        nickname: row.get(1)?,
        content: row.get(2)?,
        created_at: row.get(3)?,
        parent_id: row.get(4)?,
        reply_to_nickname: row.get(5)?,
        reply_to_content: row.get(6)?,
    })
}

#[derive(Debug)]
enum WriteOutcome {
    Saved(Comment, i64),
    InvalidParent,
    Conflict,
}

impl AuthService {
    async fn read_comments(&self, query: CommentQuery, count_only: bool) -> Result<CommentPage> {
        self.with_connection("读取评论", move |connection| {
            let tx = connection.transaction()?;
            let total = tx.query_row("SELECT COUNT(*) FROM comments WHERE category=?1 AND source=?2 AND media_id=?3",
                params![query.category.as_str(),query.source,query.media_id], |r| r.get(0))?;
            let mut items = Vec::new();
            if !count_only {
                // 一次返回完整关系，避免主评论与回复被分页截断。
                let mut statement = tx.prepare(&format!("{SELECT} WHERE c.category=?1 AND c.source=?2 AND c.media_id=?3 ORDER BY c.id DESC"))?;
                items = statement.query_map(params![query.category.as_str(),query.source,query.media_id], read_comment)?.collect::<rusqlite::Result<Vec<_>>>()?;
            }
            Ok(CommentPage { items,total })
        }).await
    }

    async fn write_comment(&self, user_id: i64, input: CreateComment) -> Result<WriteOutcome> {
        let version = self.engagement_version.clone();
        self.with_connection("保存评论", move |connection| {
            let tx = connection.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            // 同一发送请求可以安全重试，避免超时后重复评论。
            let existing = tx.query_row("SELECT id, category, source, media_id, content, parent_id FROM comments WHERE user_id=?1 AND request_id=?2",
                params![user_id,input.request_id], |r| Ok((r.get::<_,i64>(0)?,r.get::<_,String>(1)?,r.get::<_,String>(2)?,r.get::<_,String>(3)?,r.get::<_,String>(4)?,r.get::<_,Option<i64>>(5)?))).optional()?;
            let inserted = existing.is_none();
            let id = if let Some((id,category,source,media_id,content,parent)) = existing {
                if category != input.category.as_str() || source != input.source || media_id != input.media_id || content != input.content || parent != input.parent_id {
                    return Ok(WriteOutcome::Conflict);
                }
                id
            } else {
                if let Some(parent) = input.parent_id {
                    let valid: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM comments WHERE id=?1 AND category=?2 AND source=?3 AND media_id=?4)",
                        params![parent,input.category.as_str(),input.source,input.media_id], |r|r.get(0))?;
                    if !valid { return Ok(WriteOutcome::InvalidParent); }
                }
                tx.execute("INSERT INTO comments(user_id,category,source,media_id,parent_id,content,request_id,created_at) VALUES (?1,?2,?3,?4,?5,?6,?7,?8)",
                    params![user_id,input.category.as_str(),input.source,input.media_id,input.parent_id,input.content,input.request_id,unix_timestamp()?])?;
                tx.last_insert_rowid()
            };
            let item = tx.query_row(&format!("{SELECT} WHERE c.id=?1"), [id], read_comment)?;
            let total = tx.query_row("SELECT COUNT(*) FROM comments WHERE category=?1 AND source=?2 AND media_id=?3",
                params![input.category.as_str(),input.source,input.media_id], |r|r.get(0))?;
            tx.commit()?;
            if inserted { version.fetch_add(1, Ordering::AcqRel); }
            Ok(WriteOutcome::Saved(item,total))
        }).await
    }
}

fn unavailable(error: anyhow::Error) -> Response {
    tracing::warn!("评论数据库操作失败：{error:#}");
    error_response(
        StatusCode::SERVICE_UNAVAILABLE,
        "comments_unavailable",
        "评论服务暂时不可用，请稍后重试",
    )
}

fn json_response(value: impl Serialize) -> Response {
    ([(CACHE_CONTROL, "no-store")], Json(value)).into_response()
}

pub async fn list(State(state): State<AppState>, Query(query): Query<CommentQuery>) -> Response {
    if !query.valid() {
        return error_response(
            StatusCode::BAD_REQUEST,
            "invalid_comment_query",
            "评论资源参数无效",
        );
    }
    match state.auth.read_comments(query, false).await {
        Ok(page) => json_response(page),
        Err(e) => unavailable(e),
    }
}

pub async fn count(State(state): State<AppState>, Query(query): Query<CommentQuery>) -> Response {
    if !query.valid() {
        return error_response(
            StatusCode::BAD_REQUEST,
            "invalid_comment_query",
            "评论资源参数无效",
        );
    }
    match state.auth.read_comments(query, true).await {
        Ok(page) => json_response(serde_json::json!({"total":page.total})),
        Err(e) => unavailable(e),
    }
}

pub async fn create(
    State(state): State<AppState>,
    Extension(session): Extension<RequestSession>,
    Json(mut input): Json<CreateComment>,
) -> Response {
    input.content = input.content.trim().to_owned();
    let query = CommentQuery {
        category: input.category,
        source: input.source.clone(),
        media_id: input.media_id.clone(),
    };
    if !query.valid()
        || input.content.is_empty()
        || input.content.chars().count() > 500
        || input.content.chars().any(|c| c.is_control() && c != '\n')
        || input.parent_id.is_some_and(|v| v <= 0)
        || !(8..=80).contains(&input.request_id.len())
        || !input
            .request_id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || c == b'-')
    {
        return error_response(
            StatusCode::BAD_REQUEST,
            "invalid_comment",
            "请输入 1–500 字的评论，并检查回复对象",
        );
    }
    let exists = match input.category {
        FavoriteCategory::EarlyLearning => state
            .catalog
            .snapshot()
            .await
            .find(&input.media_id)
            .is_some(),
        category => {
            let Some(cloud) = state
                .cloud
                .as_ref()
                .filter(|c| cloud_source_key(c) == input.source)
            else {
                return error_response(
                    StatusCode::CONFLICT,
                    "source_changed",
                    "内容来源已变化，请刷新列表后重试",
                );
            };
            let kind = if category == FavoriteCategory::CloudVideo {
                CloudMediaKind::Video
            } else {
                CloudMediaKind::Photo
            };
            match cloud.find_media(kind, &input.media_id).await {
                Ok(item) => item.is_some(),
                Err(_) => {
                    return error_response(
                        StatusCode::SERVICE_UNAVAILABLE,
                        "media_unavailable",
                        "暂时无法确认内容，请稍后重试",
                    );
                }
            }
        }
    };
    if !exists {
        return error_response(
            StatusCode::NOT_FOUND,
            "media_not_found",
            "内容已不存在，无法发表评论",
        );
    }
    match state.auth.write_comment(session.user.id, input).await {
        Ok(WriteOutcome::Saved(item, total)) => {
            json_response(serde_json::json!({"item":item,"total":total}))
        }
        Ok(WriteOutcome::InvalidParent) => error_response(
            StatusCode::BAD_REQUEST,
            "invalid_reply",
            "回复对象不属于当前内容",
        ),
        Ok(WriteOutcome::Conflict) => error_response(
            StatusCode::CONFLICT,
            "comment_request_conflict",
            "发送内容已变化，请重新发送",
        ),
        Err(e) => unavailable(e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::auth::open_connection;
    fn query(media: &str) -> CommentQuery {
        CommentQuery {
            category: FavoriteCategory::EarlyLearning,
            source: "local".into(),
            media_id: media.into(),
        }
    }
    fn input(media: &str, request: &str, parent: Option<i64>) -> CreateComment {
        CreateComment {
            category: FavoriteCategory::EarlyLearning,
            source: "local".into(),
            media_id: media.into(),
            content: "一起看视频🍍".into(),
            parent_id: parent,
            request_id: request.into(),
        }
    }
    #[tokio::test]
    async fn 并发登录鉴权与收藏评论读写保持一致() {
        let dir = tempfile::tempdir().unwrap();
        let auth = AuthService::for_tests(dir.path().join("auth.db"));
        let writes = futures_util::future::join_all((0..32).map(|i| {
            let service = auth.clone();
            async move {
                let user = service
                    .authenticate(crate::auth::TEST_SESSION_TOKEN.into())
                    .await
                    .unwrap()
                    .unwrap();
                let media = format!("media-{i}");
                service
                    .set_favorite(
                        user.id,
                        FavoriteCategory::EarlyLearning,
                        "local".into(),
                        media.clone(),
                        Some(media.clone()),
                    )
                    .await
                    .unwrap();
                let result = service
                    .write_comment(user.id, input(&media, &format!("request-{i}"), None))
                    .await
                    .unwrap();
                assert!(matches!(result, WriteOutcome::Saved(_, 1)));
            }
        }));
        let (login, ()) = tokio::join!(auth.login("yxb".into(), "test-password".into()), async {
            writes.await;
        });
        let session = login.unwrap().unwrap();
        assert_eq!(
            auth.authenticate(session.token).await.unwrap(),
            Some(session.user)
        );
        let counts = auth
            .media_engagement_counts(FavoriteCategory::EarlyLearning, "local")
            .await
            .unwrap();
        assert_eq!(counts.len(), 32);
        assert!(
            counts
                .values()
                .all(|c| c.favorite_count == 1 && c.comment_count == 1)
        );
        assert_eq!(auth.engagement_version(), 65);
    }

    #[tokio::test]
    async fn 评论回复共享昵称动态更新且重试不重复() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("auth.db");
        let auth = AuthService::for_tests(path.clone());
        open_connection(&path)
            .unwrap()
            .execute(
                "INSERT INTO users(username,password_hash,created_at) VALUES ('other','hash',0)",
                [],
            )
            .unwrap();
        let WriteOutcome::Saved(root, _) = auth
            .write_comment(1, input("video", "request-1", None))
            .await
            .unwrap()
        else {
            panic!()
        };
        for _ in 0..2 {
            let WriteOutcome::Saved(reply, total) = auth
                .write_comment(2, input("video", "request-2", Some(root.id)))
                .await
                .unwrap()
            else {
                panic!()
            };
            assert_eq!(total, 2);
            assert_eq!(reply.nickname, "other");
            assert_eq!(reply.reply_to_nickname.as_deref(), Some("yxb"));
        }
        auth.update_nickname(1, "新昵称".into()).await.unwrap();
        let page = auth.read_comments(query("video"), false).await.unwrap();
        assert_eq!(page.total, 2);
        assert_eq!(page.items[0].reply_to_nickname.as_deref(), Some("新昵称"));
        assert_eq!(page.items[1].nickname, "新昵称");
        let reply_id = page.items[0].id;
        let WriteOutcome::Saved(nested, total) = auth
            .write_comment(1, input("video", "request-3", Some(reply_id)))
            .await
            .unwrap()
        else {
            panic!()
        };
        assert_eq!(nested.parent_id, Some(reply_id));
        assert_eq!(total, 3);
        assert!(matches!(
            auth.write_comment(1, input("other-video", "request-4", Some(root.id)))
                .await
                .unwrap(),
            WriteOutcome::InvalidParent
        ));
        assert!(matches!(
            auth.write_comment(1, input("other-video", "request-1", None))
                .await
                .unwrap(),
            WriteOutcome::Conflict
        ));
        let other = auth
            .read_comments(query("other-video"), false)
            .await
            .unwrap();
        assert_eq!(other.total, 0);
    }
    #[tokio::test]
    async fn 全部评论和深层回复一次返回且三类资源来源隔离() {
        let dir = tempfile::tempdir().unwrap();
        let auth = AuthService::for_tests(dir.path().join("auth.db"));
        let mut parent = None;
        for i in 0..75 {
            let WriteOutcome::Saved(item, _) = auth
                .write_comment(1, input("id", &format!("request-{i}"), parent))
                .await
                .unwrap()
            else {
                panic!()
            };
            parent = Some(item.id);
        }
        let first = auth.read_comments(query("id"), false).await.unwrap();
        assert_eq!(first.total, 75);
        assert_eq!(first.items.len(), 75);
        assert!(first.items.last().unwrap().parent_id.is_none());
        for pair in first.items.windows(2) {
            assert_eq!(pair[0].parent_id, Some(pair[1].id));
        }
        let serialized = serde_json::to_value(&first).unwrap();
        assert!(serialized.get("nextCursor").is_none());
        auth.write_comment(1, input("id", "request-new", None))
            .await
            .unwrap();
        let second = auth.read_comments(query("id"), false).await.unwrap();
        assert_eq!(second.total, 76);
        assert_eq!(second.items.len(), 76);
        assert!(second.items[0].id > first.items[0].id);
        for category in [FavoriteCategory::CloudVideo, FavoriteCategory::CloudPhoto] {
            let mut q = query("id");
            q.category = category;
            q.source = "quark".into();
            assert_eq!(auth.read_comments(q, true).await.unwrap().total, 0);
        }
    }
}
