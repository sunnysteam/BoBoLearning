use std::{
    fs,
    ops::{Deref, DerefMut},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, bail};
use password_auth::{generate_hash, verify_password};
use rusqlite::{Connection, OptionalExtension, params};
use sha2::{Digest, Sha256};

const DATABASE_VERSION: i64 = 5;
const MAX_ACTIVE_SESSIONS_PER_USER: i64 = 20;
#[cfg(test)]
pub const TEST_SESSION_TOKEN: &str = "bobo-learning-test-session";

/// 已登录用户的公开信息。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct AuthenticatedUser {
    pub id: i64,
    pub username: String,
    pub nickname: String,
}

/// 登录成功后创建的长期会话。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct AuthSession {
    pub token: String,
    pub user: AuthenticatedUser,
    pub expires_at: i64,
}

#[derive(Clone)]
struct SqlitePool {
    path: Arc<PathBuf>,
    idle: Arc<Mutex<Vec<Connection>>>,
    permits: Arc<tokio::sync::Semaphore>,
}

impl SqlitePool {
    const MAX_IDLE: usize = 8;
    const MAX_CONNECTIONS: usize = 16;

    fn new(path: PathBuf) -> Self {
        Self {
            path: Arc::new(path),
            idle: Arc::default(),
            permits: Arc::new(tokio::sync::Semaphore::new(Self::MAX_CONNECTIONS)),
        }
    }

    fn checkout(&self) -> Result<PooledConnection<'_>> {
        let cached = self
            .idle
            .lock()
            .map_err(|_| anyhow::anyhow!("连接池锁异常"))?
            .pop();
        let connection = match cached {
            Some(conn) => conn,
            None => open_connection(&self.path)?,
        };
        Ok(PooledConnection {
            connection: Some(connection),
            pool: self,
        })
    }
}

struct PooledConnection<'a> {
    connection: Option<Connection>,
    pool: &'a SqlitePool,
}

impl Deref for PooledConnection<'_> {
    type Target = Connection;

    fn deref(&self) -> &Connection {
        self.connection.as_ref().expect("仅在析构时取走连接")
    }
}

impl DerefMut for PooledConnection<'_> {
    fn deref_mut(&mut self) -> &mut Connection {
        self.connection.as_mut().expect("仅在析构时取走连接")
    }
}

impl Drop for PooledConnection<'_> {
    fn drop(&mut self) {
        if let Some(conn) = self.connection.take()
            && conn.is_autocommit()
            && let Ok(mut idle) = self.pool.idle.lock()
            && idle.len() < SqlitePool::MAX_IDLE
        {
            idle.push(conn);
        }
    }
}

/// SQLite 用户与会话存储。
#[derive(Clone)]
pub struct AuthService {
    pool: SqlitePool,
    pub(crate) engagement_version: Arc<AtomicU64>,
    dummy_password_hash: Arc<String>,
    session_ttl: Duration,
    login_throttle: Arc<tokio::sync::Mutex<LoginThrottle>>,
}

#[derive(Default)]
struct LoginThrottle {
    consecutive_failures: u32,
    next_attempt_at: Option<Instant>,
}

impl AuthService {
    pub fn engagement_version(&self) -> u64 {
        self.engagement_version.load(Ordering::Acquire)
    }

    pub(crate) async fn with_connection<T, F>(&self, task_name: &'static str, f: F) -> Result<T>
    where
        T: Send + 'static,
        F: FnOnce(&mut Connection) -> Result<T> + Send + 'static,
    {
        let pool = self.pool.clone();
        let permit = pool.permits.clone().acquire_owned().await?;
        tokio::task::spawn_blocking(move || {
            // 请求取消后，许可仍由实际执行 SQL 的任务持有。
            let _permit = permit;
            let mut connection = pool.checkout()?;
            f(&mut connection)
        })
        .await
        .with_context(|| format!("{task_name}任务异常退出"))?
    }

    /// 初始化数据库结构，并在尚无该账号时写入初始用户。
    pub async fn initialize(
        database_path: PathBuf,
        initial_username: String,
        initial_password: String,
        session_ttl: Duration,
    ) -> Result<Self> {
        if initial_username.trim().is_empty() {
            bail!("BOBO_INITIAL_USERNAME 不能为空");
        }
        if initial_password.is_empty() {
            bail!("BOBO_INITIAL_PASSWORD 不能为空");
        }
        if session_ttl.is_zero() {
            bail!("用户会话有效期必须大于 0");
        }

        let path = database_path.clone();
        let username = initial_username.trim().to_owned();
        tokio::task::spawn_blocking(move || {
            initialize_database(&path, &username, &initial_password)
        })
        .await
        .context("初始化用户数据库任务异常退出")??;

        Ok(Self {
            pool: SqlitePool::new(database_path),
            engagement_version: Arc::new(AtomicU64::new(1)),
            // 用户不存在时仍执行一次等价的密码校验，减少账号枚举的时序差异。
            dummy_password_hash: Arc::new(generate_hash("bobo-learning-invalid-user")),
            session_ttl,
            login_throttle: Arc::new(tokio::sync::Mutex::new(LoginThrottle::default())),
        })
    }

    /// 校验账号密码并创建一个新的随机会话。
    pub async fn login(&self, username: String, password: String) -> Result<Option<AuthSession>> {
        // 小规模私有服务对登录尝试串行并渐进退避，避免简单密码被并发穷举。
        let mut throttle = self.login_throttle.lock().await;
        if let Some(next_attempt_at) = throttle.next_attempt_at {
            tokio::time::sleep_until(next_attempt_at.into()).await;
        }
        let dummy_password_hash = self.dummy_password_hash.clone();
        let ttl_seconds =
            i64::try_from(self.session_ttl.as_secs()).context("用户会话有效期超出支持范围")?;
        let result = self
            .with_connection("用户登录", move |connection| {
                let row = connection
                .query_row(
                    "SELECT id, username, password_hash, COALESCE(NULLIF(nickname, ''), username)
                     FROM users
                     WHERE username = ?1 COLLATE NOCASE AND enabled = 1",
                    [username.trim()],
                    |row| {
                        Ok((
                            row.get::<_, i64>(0)?,
                            row.get::<_, String>(1)?,
                            row.get::<_, String>(2)?,
                            row.get::<_, String>(3)?,
                        ))
                    },
                )
                .optional()
                .context("读取用户失败")?;

                let password_hash = row
                    .as_ref()
                    .map(|(_, _, hash, _)| hash.as_str())
                    .unwrap_or(dummy_password_hash.as_str());
                if verify_password(password, password_hash).is_err() || row.is_none() {
                    return Ok(None);
                }

                let (user_id, username, _, nickname) = row.expect("用户已校验存在");
                let now = unix_timestamp()?;
                let expires_at = now
                    .checked_add(ttl_seconds)
                    .context("用户会话过期时间溢出")?;
                let token = generate_session_token();
                let token_hash = hash_session_token(&token);
                let transaction = connection.transaction().context("创建登录事务失败")?;
                transaction
                    .execute("DELETE FROM sessions WHERE expires_at <= ?1", [now])
                    .context("清理过期会话失败")?;
                transaction
                    .execute(
                        "INSERT INTO sessions(token_hash, user_id, created_at, expires_at)
                     VALUES (?1, ?2, ?3, ?4)",
                        params![token_hash.as_slice(), user_id, now, expires_at],
                    )
                    .context("写入用户会话失败")?;
                transaction
                    .execute(
                        "DELETE FROM sessions
                     WHERE user_id = ?1
                       AND token_hash NOT IN (
                         SELECT token_hash FROM sessions
                         WHERE user_id = ?1
                         ORDER BY created_at DESC, rowid DESC
                         LIMIT ?2
                       )",
                        params![user_id, MAX_ACTIVE_SESSIONS_PER_USER],
                    )
                    .context("整理用户会话失败")?;
                transaction.commit().context("提交登录事务失败")?;

                Ok(Some(AuthSession {
                    token,
                    user: AuthenticatedUser {
                        id: user_id,
                        username,
                        nickname,
                    },
                    expires_at,
                }))
            })
            .await;
        match result {
            Ok(Some(_)) => {
                throttle.consecutive_failures = 0;
                throttle.next_attempt_at = None;
            }
            Ok(None) => {
                throttle.consecutive_failures = throttle.consecutive_failures.saturating_add(1);
                let delay_seconds = 1_u64
                    .checked_shl(throttle.consecutive_failures.saturating_sub(1).min(5))
                    .unwrap_or(30)
                    .min(30);
                throttle.next_attempt_at =
                    Some(Instant::now() + Duration::from_secs(delay_seconds));
            }
            Err(_) => {}
        }
        result
    }

    /// 校验 Bearer Token 或 Cookie 中的会话。
    pub async fn authenticate(&self, token: String) -> Result<Option<AuthenticatedUser>> {
        if token.is_empty() || token.len() > 160 {
            return Ok(None);
        }
        self.with_connection("用户会话校验", move |connection| {
            let now = unix_timestamp()?;
            let token_hash = hash_session_token(&token);
            let user = connection
                .query_row(
                    "SELECT users.id, users.username, COALESCE(NULLIF(users.nickname, ''), users.username)
                     FROM sessions
                     INNER JOIN users ON users.id = sessions.user_id
                     WHERE sessions.token_hash = ?1
                       AND sessions.expires_at > ?2
                       AND users.enabled = 1",
                    params![token_hash.as_slice(), now],
                    |row| {
                        Ok(AuthenticatedUser {
                            id: row.get(0)?,
                            username: row.get(1)?,
                            nickname: row.get(2)?,
                        })
                    },
                )
                .optional()
                .context("校验用户会话失败")?;
            Ok(user)
        })
        .await
    }

    /// 只修改当前用户的展示昵称，登录账号与会话保持不变。
    pub async fn update_nickname(
        &self,
        user_id: i64,
        nickname: String,
    ) -> Result<Option<AuthenticatedUser>> {
        let nickname = nickname.trim().to_owned();
        if nickname.is_empty()
            || nickname.chars().count() > 24
            || nickname.chars().any(char::is_control)
        {
            bail!("昵称需要 1–24 个字符，不能包含换行或控制字符");
        }
        self.with_connection("更新昵称", move |connection| {
            connection
                .query_row(
                    "UPDATE users SET nickname = ?1 WHERE id = ?2 AND enabled = 1
                 RETURNING id, username, nickname",
                    params![nickname, user_id],
                    |row| {
                        Ok(AuthenticatedUser {
                            id: row.get(0)?,
                            username: row.get(1)?,
                            nickname: row.get(2)?,
                        })
                    },
                )
                .optional()
                .context("保存用户昵称失败")
        })
        .await
    }

    /// 吊销指定会话。
    pub async fn logout(&self, token: String) -> Result<()> {
        if token.is_empty() || token.len() > 160 {
            return Ok(());
        }
        self.with_connection("退出登录", move |connection| {
            let token_hash = hash_session_token(&token);
            connection
                .execute(
                    "DELETE FROM sessions WHERE token_hash = ?1",
                    [token_hash.as_slice()],
                )
                .context("退出登录失败")?;
            Ok(())
        })
        .await
    }

    /// 验证数据库可读，用于健康检查。
    pub async fn health_check(&self) -> Result<()> {
        self.with_connection("用户数据库健康检查", move |connection| {
            connection
                .query_row("SELECT EXISTS(SELECT 1 FROM users LIMIT 1)", [], |_| Ok(()))
                .context("用户数据库健康检查失败")
        })
        .await
    }

    pub fn session_ttl(&self) -> Duration {
        self.session_ttl
    }

    #[cfg(test)]
    pub fn for_tests(database_path: PathBuf) -> Self {
        initialize_database(&database_path, "yxb", "test-password")
            .expect("测试用户数据库应初始化成功");
        let connection = open_connection(&database_path).expect("测试用户数据库应打开成功");
        let user_id = connection
            .query_row("SELECT id FROM users WHERE username = 'yxb'", [], |row| {
                row.get::<_, i64>(0)
            })
            .expect("测试用户应存在");
        let now = unix_timestamp().expect("测试系统时间应有效");
        let token_hash = hash_session_token(TEST_SESSION_TOKEN);
        connection
            .execute(
                "INSERT OR REPLACE INTO sessions(token_hash, user_id, created_at, expires_at)
                 VALUES (?1, ?2, ?3, ?4)",
                params![token_hash.as_slice(), user_id, now, now + 3600],
            )
            .expect("测试会话应创建成功");
        Self {
            pool: SqlitePool::new(database_path),
            engagement_version: Arc::new(AtomicU64::new(1)),
            dummy_password_hash: Arc::new(generate_hash("invalid")),
            session_ttl: Duration::from_secs(3600),
            login_throttle: Arc::new(tokio::sync::Mutex::new(LoginThrottle::default())),
        }
    }
}

fn initialize_database(path: &Path, username: &str, password: &str) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)
            .with_context(|| format!("无法创建数据库目录：{}", parent.display()))?;
    }
    let mut connection = open_connection(path)?;
    connection
        .pragma_update(None, "journal_mode", "WAL")
        .context("启用 SQLite WAL 失败")?;
    let transaction = connection.transaction().context("创建数据库迁移事务失败")?;
    let version: i64 = transaction.pragma_query_value(None, "user_version", |row| row.get(0))?;
    if version > DATABASE_VERSION {
        bail!("用户数据库版本高于当前服务支持版本");
    }
    transaction
        .execute_batch(
            "CREATE TABLE IF NOT EXISTS users (
               id INTEGER PRIMARY KEY AUTOINCREMENT,
               username TEXT NOT NULL COLLATE NOCASE UNIQUE,
               password_hash TEXT NOT NULL,
               enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0, 1)),
               created_at INTEGER NOT NULL
             );
             CREATE TABLE IF NOT EXISTS sessions (
               token_hash BLOB PRIMARY KEY NOT NULL,
               user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
               created_at INTEGER NOT NULL,
               expires_at INTEGER NOT NULL
             );
             CREATE INDEX IF NOT EXISTS idx_sessions_user_created
               ON sessions(user_id, created_at DESC);
             CREATE INDEX IF NOT EXISTS idx_sessions_expires_at
               ON sessions(expires_at);",
        )
        .context("创建用户数据库结构失败")?;

    if version < 2 {
        transaction
            .execute("ALTER TABLE users ADD COLUMN nickname TEXT", [])
            .context("添加用户昵称字段失败")?;
    }

    if version < 3 {
        transaction
            .execute_batch(crate::favorites::SCHEMA)
            .context("创建收藏表失败")?;
    }

    if version < 4 {
        transaction
            .execute_batch(crate::comments::SCHEMA)
            .context("创建评论表失败")?;
    }

    if version < 5 {
        transaction
            .execute(
                "CREATE INDEX IF NOT EXISTS idx_favorites_media
                 ON favorites(category, source, media_id)",
                [],
            )
            .context("创建收藏媒体聚合索引失败")?;
    }

    let exists = transaction
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM users WHERE username = ?1 COLLATE NOCASE)",
            [username],
            |row| row.get::<_, bool>(0),
        )
        .context("检查初始用户失败")?;
    if !exists {
        let password_hash = generate_hash(password);
        transaction
            .execute(
                "INSERT INTO users(username, password_hash, enabled, created_at)
                 VALUES (?1, ?2, 1, ?3)",
                params![username, password_hash, unix_timestamp()?],
            )
            .context("创建初始用户失败")?;
    }
    transaction
        .pragma_update(None, "user_version", DATABASE_VERSION)
        .context("更新数据库版本失败")?;
    transaction.commit().context("提交数据库迁移失败")?;
    Ok(())
}

pub(crate) fn open_connection(path: &Path) -> Result<Connection> {
    let connection = Connection::open(path)
        .with_context(|| format!("无法打开用户数据库：{}", path.display()))?;
    connection
        .busy_timeout(Duration::from_secs(5))
        .context("设置 SQLite busy_timeout 失败")?;
    connection
        .pragma_update(None, "foreign_keys", "ON")
        .context("启用 SQLite 外键失败")?;
    connection
        .pragma_update(None, "synchronous", "NORMAL")
        .context("设置 SQLite synchronous 失败")?;
    Ok(connection)
}

fn generate_session_token() -> String {
    let bytes: [u8; 32] = rand::random();
    let mut token = String::with_capacity(64);
    for byte in bytes {
        use std::fmt::Write;
        write!(&mut token, "{byte:02x}").expect("写入 String 不会失败");
    }
    token
}

fn hash_session_token(token: &str) -> [u8; 32] {
    Sha256::digest(token.as_bytes()).into()
}

pub(crate) fn unix_timestamp() -> Result<i64> {
    let seconds = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .context("系统时间早于 Unix Epoch")?
        .as_secs();
    i64::try_from(seconds).context("系统时间超出支持范围")
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[tokio::test]
    async fn 健康检查要求连接可读用户表() {
        let root = tempdir().unwrap();
        let mut auth = AuthService::for_tests(root.path().join("auth.db"));
        auth.health_check().await.unwrap();
        auth.pool = SqlitePool::new(root.path().join("empty.db"));
        let error = auth.health_check().await.unwrap_err();
        let detail = format!("{error:#}");
        assert!(detail.contains("no such table: users"), "{detail}");
    }

    #[tokio::test]
    async fn 连接复用且未提交事务丢弃并回滚() {
        let root = tempdir().unwrap();
        let auth = AuthService::for_tests(root.path().join("auth.db"));
        auth.with_connection("设置连接标记", |db| {
            db.pragma_update(None, "cache_size", 777)?;
            Ok(())
        })
        .await
        .unwrap();
        assert_eq!(auth.pool.idle.lock().unwrap().len(), 1);
        auth.with_connection("检查复用", |db| {
            let size: i64 = db.pragma_query_value(None, "cache_size", |row| row.get(0))?;
            assert_eq!(size, 777);
            db.execute_batch("BEGIN; UPDATE users SET enabled=0")?;
            assert!(!db.is_autocommit());
            Ok(())
        })
        .await
        .unwrap();
        assert!(auth.pool.idle.lock().unwrap().is_empty());
        assert!(
            auth.authenticate(TEST_SESSION_TOKEN.into())
                .await
                .unwrap()
                .is_some()
        );
        auth.with_connection("禁用账号", |db| {
            db.execute("UPDATE users SET enabled=0", [])?;
            Ok(())
        })
        .await
        .unwrap();
        assert!(
            auth.authenticate(TEST_SESSION_TOKEN.into())
                .await
                .unwrap()
                .is_none()
        );
    }

    #[tokio::test]
    async fn 收藏聚合索引升级保留昵称收藏评论与登录会话() {
        let root = tempdir().unwrap();
        let path = root.path().join("v4.db");
        let service = AuthService::for_tests(path.clone());
        service.update_nickname(1, "保留昵称".into()).await.unwrap();
        service
            .set_favorite(
                1,
                crate::favorites::FavoriteCategory::CloudVideo,
                "quark".into(),
                "video-id".into(),
                Some("保留收藏".into()),
            )
            .await
            .unwrap();

        let connection = open_connection(&path).unwrap();
        connection
            .execute(
                "INSERT INTO comments(
                   user_id, category, source, media_id, content, request_id, created_at
                 ) VALUES (1, 'cloud_video', 'quark', 'video-id', '保留评论', 'migration-v5', 1)",
                [],
            )
            .unwrap();
        connection
            .execute_batch("DROP INDEX idx_favorites_media; PRAGMA user_version=4;")
            .unwrap();
        drop(connection);

        initialize_database(&path, "yxb", "should-not-replace").unwrap();

        assert_eq!(
            service
                .authenticate(TEST_SESSION_TOKEN.into())
                .await
                .unwrap()
                .unwrap()
                .nickname,
            "保留昵称"
        );
        let favorites = service.list_favorites(1).await.unwrap();
        assert_eq!(favorites.len(), 1);
        assert_eq!(favorites[0].media_id, "video-id");
        assert_eq!(favorites[0].title, "保留收藏");
        assert!(
            service
                .login("yxb".into(), "test-password".into())
                .await
                .unwrap()
                .is_some()
        );

        let connection = open_connection(&path).unwrap();
        assert_eq!(
            connection
                .query_row(
                    "SELECT content FROM comments WHERE request_id='migration-v5'",
                    [],
                    |row| row.get::<_, String>(0),
                )
                .unwrap(),
            "保留评论"
        );
        assert_eq!(
            connection
                .query_row(
                    "SELECT COUNT(*) FROM sqlite_master
                     WHERE type='index' AND name='idx_favorites_media'",
                    [],
                    |row| row.get::<_, i64>(0),
                )
                .unwrap(),
            1
        );
        assert_eq!(
            connection
                .pragma_query_value(None, "user_version", |row| row.get::<_, i64>(0))
                .unwrap(),
            5
        );
    }

    #[tokio::test]
    async fn 评论表升级保留收藏昵称与登录会话() {
        let root = tempdir().unwrap();
        let path = root.path().join("v3.db");
        let service = AuthService::for_tests(path.clone());
        service.update_nickname(1, "昵称".into()).await.unwrap();
        service
            .set_favorite(
                1,
                crate::favorites::FavoriteCategory::EarlyLearning,
                "local".into(),
                "id".into(),
                Some("标题".into()),
            )
            .await
            .unwrap();
        open_connection(&path)
            .unwrap()
            .execute_batch("DROP TABLE comments; PRAGMA user_version=3;")
            .unwrap();
        initialize_database(&path, "yxb", "should-not-replace").unwrap();
        assert_eq!(
            service
                .authenticate(TEST_SESSION_TOKEN.into())
                .await
                .unwrap()
                .unwrap()
                .nickname,
            "昵称"
        );
        assert_eq!(service.list_favorites(1).await.unwrap().len(), 1);
        assert!(
            service
                .login("yxb".into(), "test-password".into())
                .await
                .unwrap()
                .is_some()
        );
        let connection = open_connection(&path).unwrap();
        assert_eq!(
            connection
                .query_row("SELECT COUNT(*) FROM comments", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            0
        );
        assert_eq!(
            connection
                .pragma_query_value(None, "user_version", |r| r.get::<_, i64>(0))
                .unwrap(),
            DATABASE_VERSION
        );
    }

    #[tokio::test]
    async fn 昵称数据库升级收藏表保留昵称密码与会话() {
        let root = tempdir().unwrap();
        let path = root.path().join("v2.db");
        let service = AuthService::for_tests(path.clone());
        service.update_nickname(1, "保留昵称".into()).await.unwrap();
        let connection = open_connection(&path).unwrap();
        connection
            .execute_batch("DROP TABLE favorites; PRAGMA user_version=2;")
            .unwrap();
        drop(connection);
        initialize_database(&path, "yxb", "should-not-replace").unwrap();
        let user = service
            .authenticate(TEST_SESSION_TOKEN.into())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(user.nickname, "保留昵称");
        assert!(
            service
                .login("yxb".into(), "test-password".into())
                .await
                .unwrap()
                .is_some()
        );
        assert!(service.list_favorites(user.id).await.unwrap().is_empty());
    }

    #[tokio::test]
    async fn 旧数据库迁移保留会话并持久化独立昵称() {
        let root = tempdir().unwrap();
        let path = root.path().join("auth.db");
        let service = AuthService::for_tests(path.clone());
        let user = service
            .authenticate(TEST_SESSION_TOKEN.to_owned())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(user.nickname, "yxb");
        let connection = open_connection(&path).unwrap();
        connection
            .execute_batch("ALTER TABLE users DROP COLUMN nickname; PRAGMA user_version = 1;")
            .unwrap();
        connection.execute("INSERT INTO users(username, password_hash, created_at) VALUES ('other', 'hash', 0)", []).unwrap();
        drop(connection);
        initialize_database(&path, "yxb", "different-password").unwrap();
        let updated = service
            .update_nickname(user.id, " 小菠萝 ".to_owned())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(updated.nickname, "小菠萝");
        assert_eq!(updated.username, "yxb");
        initialize_database(&path, "yxb", "different-password").unwrap();
        assert_eq!(
            service
                .authenticate(TEST_SESSION_TOKEN.to_owned())
                .await
                .unwrap(),
            Some(updated.clone())
        );
        assert_eq!(
            service
                .login("yxb".to_owned(), "test-password".to_owned())
                .await
                .unwrap()
                .unwrap()
                .user,
            updated
        );
        let connection = open_connection(&path).unwrap();
        let other: Option<String> = connection
            .query_row(
                "SELECT nickname FROM users WHERE username = 'other'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(other, None);
        assert_eq!(
            connection
                .pragma_query_value(None, "user_version", |r| r.get::<_, i64>(0))
                .unwrap(),
            DATABASE_VERSION
        );
        for nickname in [" ".to_owned(), "字".repeat(25), "名字\n换行".to_owned()] {
            assert!(service.update_nickname(user.id, nickname).await.is_err());
        }
    }

    #[tokio::test]
    async fn 初始用户只保存密码哈希并支持登录退出() {
        let directory = tempdir().expect("临时目录应创建成功");
        let database_path = directory.path().join("data/bobo.db");
        let service = AuthService::initialize(
            database_path.clone(),
            "yxb".to_owned(),
            "test-password".to_owned(),
            Duration::from_secs(60),
        )
        .await
        .expect("认证服务应初始化成功");

        let connection = open_connection(&database_path).expect("数据库应打开成功");
        let stored: String = connection
            .query_row(
                "SELECT password_hash FROM users WHERE username = 'yxb'",
                [],
                |row| row.get(0),
            )
            .expect("初始用户应存在");
        assert_ne!(stored, "test-password");
        assert!(stored.starts_with("$argon2"));

        assert!(
            service
                .login("yxb".to_owned(), "wrong".to_owned())
                .await
                .expect("错误密码应正常返回")
                .is_none()
        );
        let session = service
            .login("YXB".to_owned(), "test-password".to_owned())
            .await
            .expect("登录应正常返回")
            .expect("正确密码应登录成功");
        assert_eq!(session.user.username, "yxb");
        assert_eq!(session.token.len(), 64);
        assert_eq!(
            service
                .authenticate(session.token.clone())
                .await
                .expect("会话应校验成功"),
            Some(session.user)
        );

        service
            .logout(session.token.clone())
            .await
            .expect("退出应成功");
        assert!(
            service
                .authenticate(session.token)
                .await
                .expect("退出后的会话应正常判定")
                .is_none()
        );
    }

    #[tokio::test]
    async fn 重启不会覆盖已有用户密码() {
        let directory = tempdir().expect("临时目录应创建成功");
        let database_path = directory.path().join("bobo.db");
        AuthService::initialize(
            database_path.clone(),
            "yxb".to_owned(),
            "first-password".to_owned(),
            Duration::from_secs(60),
        )
        .await
        .expect("首次初始化应成功");
        let service = AuthService::initialize(
            database_path,
            "yxb".to_owned(),
            "second-password".to_owned(),
            Duration::from_secs(60),
        )
        .await
        .expect("再次初始化应成功");

        assert!(
            service
                .login("yxb".to_owned(), "first-password".to_owned())
                .await
                .expect("登录应正常返回")
                .is_some()
        );
        assert!(
            service
                .login("yxb".to_owned(), "second-password".to_owned())
                .await
                .expect("登录应正常返回")
                .is_none()
        );
    }
}
