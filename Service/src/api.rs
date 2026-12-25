pub(crate) mod cloud_filename;

use std::{path::PathBuf, sync::Arc};

use axum::{
    Extension, Json, Router,
    body::Body,
    extract::{Path, Query, Request, State},
    http::{
        HeaderMap, HeaderName, HeaderValue, Method, StatusCode,
        header::{
            ACCEPT_RANGES, AUTHORIZATION, CACHE_CONTROL, CONTENT_DISPOSITION, CONTENT_LENGTH,
            CONTENT_RANGE, CONTENT_TYPE, COOKIE, ETAG, IF_MODIFIED_SINCE, IF_NONE_MATCH,
            LAST_MODIFIED, RANGE, SET_COOKIE, VARY, WWW_AUTHENTICATE,
        },
    },
    middleware::{self, Next},
    response::{IntoResponse, Redirect, Response},
    routing::{MethodRouter, any, get, post},
};
use serde::{Deserialize, Serialize};
use tower::ServiceExt;
use tower_http::{cors::CorsLayer, services::ServeFile};

use crate::auth::{AuthService, AuthenticatedUser};
use crate::cloud::{
    CloudContentResponse, CloudMediaKind, CloudSource, CloudSourceError, ConditionalHeaders,
};
use crate::discovery::{CatalogStore, VideoEntry};
use crate::favorites::{FavoriteCategory, FavoriteRecord};
use crate::hls::HlsManager;
use crate::quark::QuarkCloudError;
use crate::update::UpdateManifest;
use tracing::warn;

/// Axum 共享状态。
#[derive(Clone)]
pub struct AppState {
    pub catalog: CatalogStore,
    pub hls: HlsManager,
    pub update_dir: PathBuf,
    pub cloud: Option<CloudSource>,
    pub auth: AuthService,
    pub cors_origins: Vec<HeaderValue>,
}

#[derive(Serialize)]
struct HealthResponse {
    status: &'static str,
}

#[derive(Serialize)]
struct VideoListResponse {
    items: Vec<VideoResponse>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct VideoResponse {
    id: String,
    title: String,
    folder_path: String,
    cover_url: String,
    stream_url: String,
    hls_url: Option<String>,
    hls_status: &'static str,
}

#[derive(Serialize)]
struct CloudMediaListResponse<'a> {
    items: Vec<CloudMediaResponse<'a>>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct CloudMediaResponse<'a> {
    source: &'static str,
    id: &'a str,
    title: &'a str,
    file_name: &'a str,
    kind: &'static str,
    size_bytes: i64,
    modified_at: i64,
    favorite_count: i64,
    comment_count: i64,
    thumbnail_url: String,
    content_url: String,
    direct_content_url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    edge_content_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    android_direct_lease_url: Option<String>,
}

#[derive(Serialize)]
struct ErrorEnvelope {
    error: ErrorResponse,
}

#[derive(Serialize)]
struct ErrorResponse {
    code: &'static str,
    message: &'static str,
}

#[derive(Deserialize)]
struct EdgeResolveQuery {
    expires: u64,
    ticket: String,
    #[serde(default)]
    force: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct EdgeLeaseResponse {
    url: String,
    puus: String,
    playable_size_bytes: u64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct AndroidDirectLeaseResponse {
    url: String,
    cookie: String,
    playable_size_bytes: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LoginRequest {
    username: String,
    password: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct LoginResponse {
    access_token: String,
    expires_at: i64,
    user: UserResponse,
}

#[derive(Serialize)]
struct SessionResponse {
    user: UserResponse,
}

#[derive(Serialize)]
struct UserResponse {
    id: i64,
    username: String,
    nickname: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct UpdateProfileRequest {
    nickname: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct SetFavoriteRequest {
    category: FavoriteCategory,
    source: String,
    media_id: String,
    is_favorite: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct FavoriteResponse {
    #[serde(flatten)]
    record: FavoriteRecord,
    cover_url: Option<String>,
    available: bool,
}

#[derive(Clone)]
pub(crate) struct RequestSession {
    token: String,
    pub(crate) user: AuthenticatedUser,
}

/// 构建独立的媒体 API 路由。
pub fn build_router(state: AppState) -> Router {
    let cors_origins = state.cors_origins.clone();
    // Axum 的方法路由会给空体补 Content-Length: 0，待 GET/HEAD 处理完再清理。
    let cloud_route = |route: MethodRouter<AppState>| {
        tower::util::MapResponse::new(route.with_state(state.clone()), |mut response: Response| {
            if response.status() == StatusCode::NOT_MODIFIED {
                for name in [CONTENT_LENGTH, CONTENT_TYPE, CONTENT_RANGE, ACCEPT_RANGES] {
                    response.headers_mut().remove(name);
                }
            }
            response
        })
    };
    let protected_api = Router::new()
        .route("/videos", get(list_videos))
        .route("/videos/{id}/cover", get(serve_cover))
        .route("/videos/{id}/stream", get(serve_stream))
        .route("/videos/{id}/hls/{version}/{file}", get(serve_hls_asset))
        .route_service("/cloud/videos", cloud_route(get(list_cloud_videos)))
        .route_service("/cloud/photos", cloud_route(get(list_cloud_photos)))
        .route_service(
            "/cloud/media/{id}/thumbnail",
            cloud_route(get(serve_cloud_thumbnail)),
        )
        .route("/cloud/media/{id}/content", get(serve_cloud_content))
        .route("/cloud/media/{id}/direct", get(serve_cloud_direct))
        .route(
            "/cloud/media/{id}/android-direct-lease",
            get(resolve_android_direct_lease),
        )
        .route("/auth/session", get(current_session))
        .route("/auth/profile", post(update_profile))
        .route("/favorites", get(list_favorites).post(set_favorite))
        .route(
            "/comments",
            get(crate::comments::list).post(crate::comments::create),
        )
        .route("/comments/count", get(crate::comments::count))
        .route("/auth/logout", post(logout))
        .route_layer(middleware::from_fn_with_state(
            state.auth.clone(),
            require_auth,
        ));
    let public_api = Router::new()
        .route("/auth/login", post(login))
        .route("/internal/edge/quark/{id}", get(resolve_quark_edge_lease))
        .route("/app-updates/latest", get(latest_update))
        .route(
            "/app-updates/packages/{file_name}",
            get(serve_update_package),
        );
    let api = public_api.merge(protected_api).fallback(api_not_found);

    let cors = CorsLayer::new()
        .allow_origin(cors_origins)
        .allow_credentials(true)
        .allow_methods([Method::GET, Method::HEAD, Method::POST])
        .allow_headers([
            RANGE,
            AUTHORIZATION,
            CONTENT_TYPE,
            IF_NONE_MATCH,
            IF_MODIFIED_SINCE,
        ])
        .expose_headers([
            ACCEPT_RANGES,
            CONTENT_LENGTH,
            CONTENT_RANGE,
            CONTENT_TYPE,
            ETAG,
            LAST_MODIFIED,
        ]);

    Router::new()
        .route("/healthz", get(health))
        .nest("/api/v1", api)
        .route("/api/{*path}", any(api_not_found))
        .fallback(api_not_found)
        .layer(cors)
        .with_state(state)
}

async fn health(State(state): State<AppState>) -> Response {
    match state.auth.health_check().await {
        Ok(()) => Json(HealthResponse { status: "ok" }).into_response(),
        Err(error) => {
            warn!("用户数据库健康检查失败：{error:#}");
            error_response(
                StatusCode::SERVICE_UNAVAILABLE,
                "database_unavailable",
                "用户数据库暂时不可用",
            )
        }
    }
}

async fn login(State(state): State<AppState>, Json(input): Json<LoginRequest>) -> Response {
    let username = input.username.trim();
    if username.is_empty()
        || username.chars().count() > 64
        || input.password.is_empty()
        || input.password.chars().count() > 256
    {
        return error_response(
            StatusCode::BAD_REQUEST,
            "invalid_login_input",
            "请输入正确的账号和密码",
        );
    }

    match state.auth.login(username.to_owned(), input.password).await {
        Ok(Some(session)) => {
            let cookie = session_cookie(&session.token, state.auth.session_ttl());
            let mut response = Json(LoginResponse {
                access_token: session.token,
                expires_at: session.expires_at,
                user: UserResponse::from(session.user),
            })
            .into_response();
            response.headers_mut().insert(
                SET_COOKIE,
                HeaderValue::from_str(&cookie).expect("会话 Cookie 应有效"),
            );
            response
                .headers_mut()
                .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
            response
        }
        Ok(None) => unauthorized_response("账号或密码不正确"),
        Err(error) => {
            warn!("用户登录失败：{error:#}");
            error_response(
                StatusCode::SERVICE_UNAVAILABLE,
                "auth_unavailable",
                "登录服务暂时不可用，请稍后再试",
            )
        }
    }
}

async fn current_session(
    State(state): State<AppState>,
    Extension(session): Extension<RequestSession>,
) -> Response {
    let cookie = session_cookie(&session.token, state.auth.session_ttl());
    let mut response = Json(SessionResponse {
        user: UserResponse::from(session.user),
    })
    .into_response();
    response.headers_mut().insert(
        SET_COOKIE,
        HeaderValue::from_str(&cookie).expect("会话 Cookie 应有效"),
    );
    response
        .headers_mut()
        .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

async fn update_profile(
    State(state): State<AppState>,
    Extension(session): Extension<RequestSession>,
    Json(input): Json<UpdateProfileRequest>,
) -> Response {
    let nickname = input.nickname.trim();
    if nickname.is_empty()
        || nickname.chars().count() > 24
        || nickname.chars().any(char::is_control)
    {
        return error_response(
            StatusCode::BAD_REQUEST,
            "invalid_nickname",
            "昵称需要 1–24 个字符，不能包含换行或控制字符",
        );
    }
    match state
        .auth
        .update_nickname(session.user.id, nickname.to_owned())
        .await
    {
        Ok(Some(user)) => {
            let mut response = Json(SessionResponse { user: user.into() }).into_response();
            response
                .headers_mut()
                .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
            response
        }
        Ok(None) => unauthorized_response("登录已失效，请重新登录"),
        Err(error) => {
            warn!("保存用户昵称失败：{error:#}");
            error_response(
                StatusCode::SERVICE_UNAVAILABLE,
                "profile_unavailable",
                "昵称暂时无法保存，请稍后再试",
            )
        }
    }
}

pub(crate) fn cloud_source_key(cloud: &CloudSource) -> &'static str {
    match cloud {
        CloudSource::Quark(_) => "quark",
    }
}

async fn list_favorites(
    State(state): State<AppState>,
    Extension(session): Extension<RequestSession>,
) -> Response {
    let records = match state.auth.list_favorites(session.user.id).await {
        Ok(records) => records,
        Err(error) => {
            warn!("读取收藏失败：{error:#}");
            return error_response(
                StatusCode::SERVICE_UNAVAILABLE,
                "favorites_unavailable",
                "收藏暂时无法加载，请重试",
            );
        }
    };
    let catalog = state.catalog.snapshot().await;
    let items: Vec<_> = records
        .into_iter()
        .map(|record| {
            let available = match record.category {
                FavoriteCategory::EarlyLearning => catalog.find(&record.media_id).is_some(),
                _ => state
                    .cloud
                    .as_ref()
                    .is_some_and(|cloud| cloud_source_key(cloud) == record.source),
            };
            let cover_url = available.then(|| match record.category {
                FavoriteCategory::EarlyLearning => {
                    format!("/api/v1/videos/{}/cover", record.media_id)
                }
                _ => format!("/api/v1/cloud/media/{}/thumbnail", record.media_id),
            });
            FavoriteResponse {
                record,
                cover_url,
                available,
            }
        })
        .collect();
    let mut response = Json(serde_json::json!({"items": items})).into_response();
    response
        .headers_mut()
        .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

async fn set_favorite(
    State(state): State<AppState>,
    Extension(session): Extension<RequestSession>,
    Json(input): Json<SetFavoriteRequest>,
) -> Response {
    let source_valid = match input.category {
        FavoriteCategory::EarlyLearning => input.source == "local",
        _ => input.source == "quark" || (!input.is_favorite && input.source == "baidu"),
    };
    if !source_valid
        || input.media_id.is_empty()
        || input.media_id.len() > 128
        || !input
            .media_id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_')
    {
        return error_response(
            StatusCode::BAD_REQUEST,
            "invalid_favorite",
            "收藏资源标识无效",
        );
    }
    // 添加时验证真实资源；取消时不依赖资源仍存在，已下架的收藏也可清理。
    let title = if input.is_favorite {
        match input.category {
            FavoriteCategory::EarlyLearning => {
                let Some(entry) = state.catalog.snapshot().await.find(&input.media_id) else {
                    return error_response(
                        StatusCode::NOT_FOUND,
                        "media_not_found",
                        "内容已不存在，无法加入收藏",
                    );
                };
                Some(entry.title.clone())
            }
            category => {
                let Some(cloud) = state
                    .cloud
                    .as_ref()
                    .filter(|cloud| cloud_source_key(cloud) == input.source)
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
                let entry = match cloud.find_media(kind, &input.media_id).await {
                    Ok(entry) => entry,
                    Err(error) => return cloud_error_response(error),
                };
                let Some(entry) = entry else {
                    return error_response(
                        StatusCode::NOT_FOUND,
                        "media_not_found",
                        "内容已不存在，无法加入收藏",
                    );
                };
                Some(entry.file_name)
            }
        }
    } else {
        None
    };
    if let Err(error) = state
        .auth
        .set_favorite(
            session.user.id,
            input.category,
            input.source,
            input.media_id,
            title,
        )
        .await
    {
        warn!("更新收藏失败：{error:#}");
        return error_response(
            StatusCode::SERVICE_UNAVAILABLE,
            "favorites_unavailable",
            "收藏暂时无法保存，请重试",
        );
    }
    let mut response = Json(serde_json::json!({"isFavorite": input.is_favorite})).into_response();
    response
        .headers_mut()
        .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

async fn logout(
    State(state): State<AppState>,
    Extension(session): Extension<RequestSession>,
) -> Response {
    if let Err(error) = state.auth.logout(session.token).await {
        warn!("退出登录失败：{error:#}");
        return error_response(
            StatusCode::SERVICE_UNAVAILABLE,
            "auth_unavailable",
            "退出登录暂时失败，请稍后再试",
        );
    }
    let mut response = StatusCode::NO_CONTENT.into_response();
    response.headers_mut().insert(
        SET_COOKIE,
        HeaderValue::from_static(
            "bobo_session=; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=0",
        ),
    );
    response
}

async fn require_auth(
    State(auth): State<AuthService>,
    mut request: Request,
    next: Next,
) -> Response {
    let Some(token) = session_token(request.headers()) else {
        return unauthorized_response("请先登录后再访问");
    };
    match auth.authenticate(token.clone()).await {
        Ok(Some(user)) => {
            request
                .extensions_mut()
                .insert(RequestSession { token, user });
            next.run(request).await
        }
        Ok(None) => unauthorized_response("登录已失效，请重新登录"),
        Err(error) => {
            warn!("用户会话校验失败：{error:#}");
            error_response(
                StatusCode::SERVICE_UNAVAILABLE,
                "auth_unavailable",
                "登录服务暂时不可用，请稍后再试",
            )
        }
    }
}

fn session_token(headers: &axum::http::HeaderMap) -> Option<String> {
    if let Some(value) = headers
        .get(AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        && let Some(token) = value.strip_prefix("Bearer ")
        && !token.is_empty()
    {
        return Some(token.to_owned());
    }
    headers
        .get_all(COOKIE)
        .iter()
        .filter_map(|value| value.to_str().ok())
        .flat_map(|value| value.split(';'))
        .filter_map(|part| part.trim().split_once('='))
        .find_map(|(name, value)| {
            (name == "bobo_session" && !value.is_empty()).then(|| value.to_owned())
        })
}

fn session_cookie(token: &str, ttl: std::time::Duration) -> String {
    format!(
        "bobo_session={token}; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age={}",
        ttl.as_secs()
    )
}

fn unauthorized_response(message: &'static str) -> Response {
    let mut response = error_response(StatusCode::UNAUTHORIZED, "authentication_required", message);
    response.headers_mut().insert(
        WWW_AUTHENTICATE,
        HeaderValue::from_static("Bearer realm=\"bobo-learning\""),
    );
    response
}

impl From<AuthenticatedUser> for UserResponse {
    fn from(user: AuthenticatedUser) -> Self {
        Self {
            id: user.id,
            username: user.username,
            nickname: user.nickname,
        }
    }
}

async fn list_videos(State(state): State<AppState>) -> Json<VideoListResponse> {
    let snapshot = state.catalog.snapshot().await;
    let mut items = Vec::with_capacity(snapshot.len());
    for entry in snapshot.entries() {
        let hls = state.hls.snapshot(&entry.id).await;
        let hls_url = hls
            .version
            .map(|version| format!("/api/v1/videos/{}/hls/{version}/index.m3u8", entry.id));
        let stream_url = if entry.is_incoming() {
            format!("/api/v1/videos/{}/stream", entry.id)
        } else {
            hls_url
                .clone()
                .unwrap_or_else(|| format!("/api/v1/videos/{}/stream", entry.id))
        };
        items.push(VideoResponse {
            id: entry.id.clone(),
            title: entry.title.clone(),
            folder_path: entry.folder_path.clone(),
            cover_url: format!("/api/v1/videos/{}/cover", entry.id),
            stream_url,
            hls_url,
            hls_status: hls.status.as_str(),
        });
    }
    Json(VideoListResponse { items })
}

async fn list_cloud_videos(State(state): State<AppState>, headers: HeaderMap) -> Response {
    list_cloud_media(state, CloudMediaKind::Video, &headers).await
}

async fn list_cloud_photos(State(state): State<AppState>, headers: HeaderMap) -> Response {
    list_cloud_media(state, CloudMediaKind::Photo, &headers).await
}

fn if_none_match_matches(header_value: &str, current_etag: &str) -> bool {
    let value = header_value.trim();
    if value == "*" {
        return true;
    }
    let opaque = current_etag.strip_prefix("W/").unwrap_or(current_etag);
    let mut quoted = false;
    value
        .split(|ch| {
            if ch == '"' {
                quoted = !quoted;
            }
            ch == ',' && !quoted
        })
        .any(|tag| {
            let tag = tag.trim();
            tag.strip_prefix("W/").unwrap_or(tag) == opaque
        })
}

fn cloud_list_response(response: impl IntoResponse, etag: Option<String>) -> Response {
    let mut response = response.into_response();
    response
        .headers_mut()
        .append(VARY, HeaderValue::from_static("Authorization, Cookie"));
    match etag {
        Some(tag) => (
            [(ETAG, tag), (CACHE_CONTROL, "private, no-cache".into())],
            response,
        )
            .into_response(),
        None => ([(CACHE_CONTROL, "no-store")], response).into_response(),
    }
}

async fn list_cloud_media(state: AppState, kind: CloudMediaKind, headers: &HeaderMap) -> Response {
    let Some(cloud) = state.cloud else {
        return cloud_disabled();
    };
    let supports_direct = cloud.supports_safe_direct();
    let supports_edge = cloud.supports_edge_direct();
    let supports_android_direct = cloud.supports_android_direct();
    let (nonce, snapshot) = match cloud.catalog_snapshot().await {
        Ok(value) => value,
        Err(error) => return cloud_error_response(error),
    };
    let mut before = state.auth.engagement_version();
    let make_tag = |version| {
        format!(
            r#"W/"cloud-{}-{nonce}-{}-{version}-{}-{}""#,
            kind.as_str(),
            snapshot.generation,
            u8::from(supports_edge),
            u8::from(supports_android_direct)
        )
    };
    let mut tag = make_tag(before);
    if headers
        .get_all(IF_NONE_MATCH)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .any(|value| if_none_match_matches(value, &tag))
    {
        return cloud_list_response(StatusCode::NOT_MODIFIED, Some(tag));
    }

    let source = cloud_source_key(&cloud);
    let (category, entries) = match kind {
        CloudMediaKind::Video => (FavoriteCategory::CloudVideo, &snapshot.videos),
        CloudMediaKind::Photo => (FavoriteCategory::CloudPhoto, &snapshot.photos),
    };
    // 互动数据只由本服务写入。与写入交错时最多重读一次，仍不稳定则不缓存。
    let mut retried = false;
    let (engagement, etag) = loop {
        match state.auth.media_engagement_counts(category, source).await {
            Ok(counts) if state.auth.engagement_version() == before => break (counts, Some(tag)),
            Ok(counts) if retried => break (counts, None),
            Ok(_) => {
                retried = true;
                before = state.auth.engagement_version();
                tag = make_tag(before);
            }
            Err(error) => {
                warn!("读取云端媒体互动计数失败，将显示为 0：{error:#}");
                break (Default::default(), None);
            }
        }
    };
    let items = entries
        .iter()
        .map(|prepared| {
            let entry = &prepared.item;
            let id = entry.id.as_str();
            let counts = engagement.get(id).copied().unwrap_or_default();
            let content_url = format!("/api/v1/cloud/media/{id}/content");
            CloudMediaResponse {
                source,
                id,
                file_name: &prepared.display_name,
                title: &entry.file_name,
                kind: entry.kind.as_str(),
                size_bytes: entry.size_bytes,
                modified_at: entry.modified_at,
                favorite_count: counts.favorite_count,
                comment_count: counts.comment_count,
                thumbnail_url: format!("/api/v1/cloud/media/{id}/thumbnail"),
                direct_content_url: if supports_direct {
                    format!("/api/v1/cloud/media/{id}/direct")
                } else {
                    content_url.clone()
                },
                edge_content_url: supports_edge.then(|| format!("/api/v1/cloud/media/{id}/direct")),
                android_direct_lease_url: supports_android_direct
                    .then(|| format!("/api/v1/cloud/media/{id}/android-direct-lease")),
                content_url,
            }
        })
        .collect();
    cloud_list_response(Json(CloudMediaListResponse { items }), etag)
}

fn conditional_header(headers: &HeaderMap, name: HeaderName) -> Option<&str> {
    let value = headers.get(name)?;
    let text = value.to_str().ok()?;
    (text.len() <= 512 && !text.contains('\t')).then_some(text)
}

async fn serve_cloud_thumbnail(
    State(state): State<AppState>,
    Path(id): Path<String>,
    request: Request,
) -> Response {
    let Some(cloud) = state.cloud else {
        return cloud_disabled();
    };
    let method = to_reqwest_method(request.method());
    let headers = request.headers();
    let if_none_match = conditional_header(headers, IF_NONE_MATCH);
    let conditional = ConditionalHeaders {
        if_none_match,
        if_modified_since: if headers.contains_key(IF_NONE_MATCH) && if_none_match.is_none() {
            None
        } else {
            conditional_header(headers, IF_MODIFIED_SINCE)
        },
    };
    match cloud.proxy_thumbnail(&id, method, conditional).await {
        Ok(upstream) => proxy_cloud_response(upstream, "private, max-age=3600"),
        Err(error) => cloud_error_response(error),
    }
}

async fn serve_cloud_content(
    State(state): State<AppState>,
    Path(id): Path<String>,
    request: Request,
) -> Response {
    let Some(cloud) = state.cloud else {
        return cloud_disabled();
    };
    let method = to_reqwest_method(request.method());
    let range = request
        .headers()
        .get(RANGE)
        .and_then(|value| value.to_str().ok());
    match cloud.proxy_content(&id, method, range).await {
        Ok(content) => proxy_cloud_content_response(content),
        Err(error) => cloud_error_response(error),
    }
}

async fn serve_cloud_direct(State(state): State<AppState>, Path(id): Path<String>) -> Response {
    let Some(cloud) = state.cloud else {
        return cloud_disabled();
    };
    match cloud.direct_content_url(&id).await {
        Ok(Some(url)) => {
            let mut response = Redirect::temporary(url.as_str()).into_response();
            response.headers_mut().insert(
                CACHE_CONTROL,
                HeaderValue::from_static("private, max-age=60"),
            );
            response
        }
        Ok(None) => {
            Redirect::temporary(&format!("/api/v1/cloud/media/{id}/content")).into_response()
        }
        Err(error) => cloud_error_response(error),
    }
}

async fn resolve_quark_edge_lease(
    State(state): State<AppState>,
    Path(id): Path<String>,
    Query(query): Query<EdgeResolveQuery>,
    headers: HeaderMap,
) -> Response {
    let Some(cloud) = state.cloud else {
        return edge_forbidden();
    };
    if id.is_empty()
        || id.len() > 512
        || query.ticket.is_empty()
        || query.ticket.len() > 256
        || !cloud.verify_edge_resolve_request(
            &id,
            query.expires,
            &query.ticket,
            query.force,
            &headers,
        )
    {
        return edge_forbidden();
    }
    match cloud.edge_lease(&id, query.force).await {
        Ok(Some(lease)) => {
            let mut response = Json(EdgeLeaseResponse {
                url: lease.url.to_string(),
                puus: lease.puus,
                playable_size_bytes: lease.playable_size,
            })
            .into_response();
            response
                .headers_mut()
                .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
            response
        }
        Ok(None) => edge_forbidden(),
        Err(error) => cloud_error_response(error),
    }
}

async fn resolve_android_direct_lease(
    State(state): State<AppState>,
    Path(id): Path<String>,
    headers: HeaderMap,
) -> Response {
    let has_bearer = headers
        .get(AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        .is_some_and(|value| value.starts_with("Bearer ") && value.len() > "Bearer ".len());
    if !has_bearer {
        return error_response(
            StatusCode::FORBIDDEN,
            "android_direct_forbidden",
            "仅支持已登录的应用客户端直连",
        );
    }
    let Some(cloud) = state.cloud else {
        return cloud_disabled();
    };
    match cloud.android_lease(&id, false).await {
        Ok(Some(lease)) => {
            let mut response = Json(AndroidDirectLeaseResponse {
                url: lease.url.to_string(),
                cookie: format!("__puus={}", lease.puus),
                playable_size_bytes: lease.playable_size,
            })
            .into_response();
            response
                .headers_mut()
                .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
            response
        }
        Ok(None) => error_response(
            StatusCode::NOT_FOUND,
            "android_direct_unavailable",
            "当前网盘来源不支持客户端直连",
        ),
        Err(error) => cloud_error_response(error),
    }
}

fn edge_forbidden() -> Response {
    error_response(
        StatusCode::FORBIDDEN,
        "edge_request_forbidden",
        "边缘播放请求无效或已过期",
    )
}

fn to_reqwest_method(method: &Method) -> reqwest::Method {
    if *method == Method::HEAD {
        reqwest::Method::HEAD
    } else {
        reqwest::Method::GET
    }
}

fn proxy_cloud_response(upstream: reqwest::Response, cache_control: &'static str) -> Response {
    let status = upstream.status();
    let mut response = Response::new(Body::empty());
    *response.status_mut() = status;
    let headers = response.headers_mut();
    headers.insert(CACHE_CONTROL, HeaderValue::from_static(cache_control));
    headers.append(VARY, HeaderValue::from_static("Authorization, Cookie"));
    for name in [ETAG, LAST_MODIFIED] {
        if let Some(value) = upstream.headers().get(&name) {
            headers.insert(name, value.clone());
        }
    }
    if status == StatusCode::NOT_MODIFIED {
        return response;
    }
    for name in [CONTENT_TYPE, CONTENT_LENGTH, CONTENT_RANGE, ACCEPT_RANGES] {
        if let Some(value) = upstream.headers().get(&name) {
            headers.insert(name, value.clone());
        }
    }
    headers.insert(
        HeaderName::from_static("x-accel-buffering"),
        HeaderValue::from_static("no"),
    );
    *response.body_mut() = Body::from_stream(upstream.bytes_stream());
    response
}

fn proxy_cloud_content_response(content: CloudContentResponse) -> Response {
    match content {
        CloudContentResponse::Upstream {
            response: upstream,
            status_override,
        } => {
            let mut response = proxy_cloud_response(upstream, "private, max-age=300");
            if let Some(status) = status_override {
                *response.status_mut() = status;
            }
            response
        }
        CloudContentResponse::Streamed {
            stream,
            status,
            content_length,
            content_range,
            content_type,
        } => {
            let mut response = Response::new(Body::from_stream(stream));
            *response.status_mut() = status;
            response.headers_mut().insert(
                CONTENT_LENGTH,
                HeaderValue::from_str(&content_length.to_string())
                    .expect("分块流长度应是有效响应头"),
            );
            response
                .headers_mut()
                .insert(ACCEPT_RANGES, HeaderValue::from_static("bytes"));
            if let Some(content_range) = content_range {
                response.headers_mut().insert(
                    CONTENT_RANGE,
                    HeaderValue::from_str(&content_range).expect("分块流 Range 应是有效响应头"),
                );
            }
            if let Some(content_type) = content_type
                && let Ok(value) = HeaderValue::from_str(&content_type)
            {
                response.headers_mut().insert(CONTENT_TYPE, value);
            }
            response.headers_mut().insert(
                CACHE_CONTROL,
                HeaderValue::from_static("private, max-age=300"),
            );
            response.headers_mut().insert(
                HeaderName::from_static("x-accel-buffering"),
                HeaderValue::from_static("no"),
            );
            response
        }
    }
}

async fn serve_cover(
    State(state): State<AppState>,
    Path(id): Path<String>,
    request: Request,
) -> Response {
    let Some(entry) = find_entry(&state, &id).await else {
        return video_not_found();
    };
    let cover_path = state
        .hls
        .resolve_cover_path(&id)
        .await
        .unwrap_or_else(|| entry.cover_path.clone());
    serve_file(cover_path, request, "private, max-age=3600").await
}

async fn serve_stream(
    State(state): State<AppState>,
    Path(id): Path<String>,
    request: Request,
) -> Response {
    let Some(entry) = find_entry(&state, &id).await else {
        return video_not_found();
    };
    if let Some(video_path) = entry.video_path.clone()
        && video_path.is_file()
    {
        let mut response = serve_file(video_path, request, "private, max-age=600").await;
        // 让多层 Nginx 立即转发视频字节，避免旧版 HTTP/2 代理先缓冲大段 Range。
        response.headers_mut().insert(
            HeaderName::from_static("x-accel-buffering"),
            HeaderValue::from_static("no"),
        );
        return response;
    }

    let hls = state.hls.snapshot(&id).await;
    let version = hls.version.or_else(|| entry.published_hls_version.clone());
    let Some(version) = version else {
        return video_not_found();
    };
    Redirect::temporary(&format!("/api/v1/videos/{id}/hls/{version}/index.m3u8")).into_response()
}

async fn serve_hls_asset(
    State(state): State<AppState>,
    Path((id, version, file)): Path<(String, String, String)>,
    request: Request,
) -> Response {
    if find_entry(&state, &id).await.is_none() {
        return video_not_found();
    }
    let Some(path) = state.hls.resolve_asset_path(&id, &version, &file).await else {
        return hls_asset_not_found();
    };
    let mut response = serve_file(path, request, "private, max-age=31536000, immutable").await;
    let content_type = if file.ends_with(".m3u8") {
        HeaderValue::from_static("application/vnd.apple.mpegurl")
    } else if file.ends_with(".m4s") {
        HeaderValue::from_static("video/iso.segment")
    } else {
        HeaderValue::from_static("video/mp4")
    };
    response.headers_mut().insert(CONTENT_TYPE, content_type);
    response
}

async fn latest_update(State(state): State<AppState>) -> Response {
    match UpdateManifest::load(&state.update_dir).await {
        Ok(Some(manifest)) => {
            let mut response = Json(manifest.to_response()).into_response();
            response
                .headers_mut()
                .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
            response
        }
        Ok(None) => StatusCode::NO_CONTENT.into_response(),
        Err(error) => {
            warn!("升级清单不可用：{error:#}");
            error_response(
                StatusCode::SERVICE_UNAVAILABLE,
                "update_manifest_unavailable",
                "升级信息暂时不可用，请稍后再试",
            )
        }
    }
}

async fn serve_update_package(
    State(state): State<AppState>,
    Path(file_name): Path<String>,
    request: Request,
) -> Response {
    let manifest = match UpdateManifest::load(&state.update_dir).await {
        Ok(Some(manifest)) => manifest,
        Ok(None) => return update_not_found(),
        Err(error) => {
            warn!("读取升级包前校验清单失败：{error:#}");
            return error_response(
                StatusCode::SERVICE_UNAVAILABLE,
                "update_manifest_unavailable",
                "升级信息暂时不可用，请稍后再试",
            );
        }
    };
    if file_name != manifest.apk_file {
        return update_not_found();
    }

    let mut response = serve_file(
        manifest.package_path(&state.update_dir),
        request,
        "private, max-age=31536000, immutable",
    )
    .await;
    response.headers_mut().insert(
        CONTENT_TYPE,
        HeaderValue::from_static("application/vnd.android.package-archive"),
    );
    if let Ok(value) = HeaderValue::from_str(&format!("attachment; filename=\"{file_name}\"")) {
        response.headers_mut().insert(CONTENT_DISPOSITION, value);
    }
    response
}

async fn find_entry(state: &AppState, id: &str) -> Option<Arc<VideoEntry>> {
    state.catalog.snapshot().await.find(id)
}

async fn serve_file(path: PathBuf, request: Request, cache_control: &'static str) -> Response {
    let response = match ServeFile::new(path).oneshot(request).await {
        Ok(response) => response.map(Body::new),
        Err(error) => match error {},
    };
    let mut response = response;
    response
        .headers_mut()
        .insert(CACHE_CONTROL, HeaderValue::from_static(cache_control));
    response
}

async fn api_not_found() -> Response {
    error_response(StatusCode::NOT_FOUND, "api_not_found", "没有找到这个接口")
}

fn video_not_found() -> Response {
    error_response(StatusCode::NOT_FOUND, "video_not_found", "没有找到这个视频")
}

fn hls_asset_not_found() -> Response {
    error_response(
        StatusCode::NOT_FOUND,
        "hls_asset_not_found",
        "这个视频的流媒体资源还没有准备好",
    )
}

fn update_not_found() -> Response {
    error_response(
        StatusCode::NOT_FOUND,
        "update_not_found",
        "没有找到这个升级包",
    )
}

fn cloud_disabled() -> Response {
    error_response(
        StatusCode::SERVICE_UNAVAILABLE,
        "cloud_disabled",
        "云端网盘内容尚未启用",
    )
}

fn cloud_error_response(error: CloudSourceError) -> Response {
    let (provider, status, code, message) = match error {
        CloudSourceError::Quark(QuarkCloudError::NotFound) => (
            "夸克网盘",
            StatusCode::NOT_FOUND,
            "quark_media_not_found",
            "没有找到这个夸克网盘文件",
        ),
        CloudSourceError::Quark(QuarkCloudError::Unauthorized) => (
            "夸克网盘",
            StatusCode::SERVICE_UNAVAILABLE,
            "quark_unauthorized",
            "夸克网盘登录已失效，请重新复制 Cookie",
        ),
        CloudSourceError::Quark(QuarkCloudError::RootNotFound) => (
            "夸克网盘",
            StatusCode::SERVICE_UNAVAILABLE,
            "quark_root_not_found",
            "夸克网盘目标目录不存在",
        ),
        CloudSourceError::Quark(QuarkCloudError::RateLimited) => (
            "夸克网盘",
            StatusCode::TOO_MANY_REQUESTS,
            "quark_rate_limited",
            "夸克网盘访问过于频繁，请稍后再试",
        ),
        CloudSourceError::Quark(QuarkCloudError::Unavailable) => (
            "夸克网盘",
            StatusCode::BAD_GATEWAY,
            "quark_unavailable",
            "夸克网盘暂时不可用，请稍后再试",
        ),
    };
    warn!("{provider}请求失败：{message}");
    error_response(status, code, message)
}

pub(crate) fn error_response(
    status: StatusCode,
    code: &'static str,
    message: &'static str,
) -> Response {
    (
        status,
        Json(ErrorEnvelope {
            error: ErrorResponse { code, message },
        }),
    )
        .into_response()
}

#[cfg(test)]
pub(crate) mod tests {
    use std::fs;

    use axum::{
        body::{Body, Bytes},
        http::header::{ACCESS_CONTROL_ALLOW_ORIGIN, ORIGIN},
    };
    use futures_util::stream;
    use http_body_util::BodyExt;
    use tempfile::{TempDir, tempdir};
    use tokio::sync::watch;

    use crate::auth::{AuthService, TEST_SESSION_TOKEN};
    use crate::discovery::scan_media;

    use super::*;

    /// 现有媒体接口测试默认使用有效会话；未登录场景单独显式构造请求。
    struct Request;

    impl Request {
        fn builder() -> axum::http::request::Builder {
            axum::http::Request::builder()
                .header(AUTHORIZATION, format!("Bearer {TEST_SESSION_TOKEN}"))
        }
    }

    fn test_app() -> (TempDir, Router, String) {
        test_app_with_cloud(None)
    }

    #[tokio::test]
    async fn 评论接口认证输入校验发送回复与计数() {
        let (_root, app, id) = test_app();
        for path in ["/api/v1/comments", "/api/v1/comments/count"] {
            let response = app
                .clone()
                .oneshot(
                    axum::http::Request::builder()
                        .uri(path)
                        .body(Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
        }
        let payload = serde_json::json!({"category":"early_learning","source":"local","mediaId":id,"content":"喜欢这个视频","requestId":"comment-0001"});
        let anon = app
            .clone()
            .oneshot(
                axum::http::Request::builder()
                    .method(Method::POST)
                    .uri("/api/v1/comments")
                    .header(CONTENT_TYPE, "application/json")
                    .body(Body::from(payload.to_string()))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(anon.status(), StatusCode::UNAUTHORIZED);
        for (field, value, status) in [
            ("content", serde_json::json!(" "), StatusCode::BAD_REQUEST),
            (
                "content",
                serde_json::json!("字".repeat(501)),
                StatusCode::BAD_REQUEST,
            ),
            (
                "source",
                serde_json::json!("quark"),
                StatusCode::BAD_REQUEST,
            ),
            (
                "mediaId",
                serde_json::json!("missing"),
                StatusCode::NOT_FOUND,
            ),
            (
                "userId",
                serde_json::json!(2),
                StatusCode::UNPROCESSABLE_ENTITY,
            ),
            ("parentId", serde_json::json!(9999), StatusCode::BAD_REQUEST),
        ] {
            let mut bad = payload.clone();
            bad[field] = value;
            let response = app
                .clone()
                .oneshot(
                    Request::builder()
                        .method(Method::POST)
                        .uri("/api/v1/comments")
                        .header(CONTENT_TYPE, "application/json")
                        .body(Body::from(bad.to_string()))
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), status, "{field}");
        }
        for _ in 0..2 {
            let response = app
                .clone()
                .oneshot(
                    Request::builder()
                        .method(Method::POST)
                        .uri("/api/v1/comments")
                        .header(CONTENT_TYPE, "application/json")
                        .body(Body::from(payload.to_string()))
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::OK);
            assert_eq!(response.headers()[CACHE_CONTROL], "no-store");
        }
        let reply = serde_json::json!({"category":"early_learning","source":"local","mediaId":id,"content":"我也是","parentId":1,"requestId":"comment-0002"});
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .method(Method::POST)
                    .uri("/api/v1/comments")
                    .header(CONTENT_TYPE, "application/json")
                    .body(Body::from(reply.to_string()))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        for suffix in ["comments", "comments/count"] {
            let response = app
                .clone()
                .oneshot(
                    Request::builder()
                        .uri(format!(
                            "/api/v1/{suffix}?category=early_learning&source=local&mediaId={id}"
                        ))
                        .body(Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap();
            let json: serde_json::Value =
                serde_json::from_slice(&response.into_body().collect().await.unwrap().to_bytes())
                    .unwrap();
            assert_eq!(json["total"], 2);
            if suffix == "comments" {
                assert_eq!(json["items"][0]["replyToNickname"], "yxb");
            }
        }
    }

    pub(crate) fn test_app_with_cloud(cloud: Option<CloudSource>) -> (TempDir, Router, String) {
        let root = tempdir().expect("临时目录应创建成功");
        test_app_in(root, cloud)
    }

    fn test_app_in(root: TempDir, cloud: Option<CloudSource>) -> (TempDir, Router, String) {
        let media = root.path().join("media");
        fs::create_dir_all(media.join("课程")).expect("媒体目录应创建成功");
        fs::write(media.join("课程/颜色.mp4"), b"0123456789").expect("视频应写入成功");
        fs::write(media.join("课程/颜色.png"), b"cover").expect("封面应写入成功");

        let report = scan_media(&media).expect("媒体扫描应成功");
        let id = report.catalog.entries()[0].id.clone();
        let updates = root.path().join("updates");
        fs::create_dir_all(&updates).expect("升级包目录应创建成功");
        let (_stop_tx, stop_rx) = watch::channel(false);
        let (hls, _worker) =
            HlsManager::start(root.path().join("hls-cache"), "ffmpeg".into(), 4, stop_rx)
                .expect("HLS 管理器应创建成功");
        let app = build_router(AppState {
            catalog: CatalogStore::new(report.catalog),
            hls,
            update_dir: updates,
            cloud,
            auth: AuthService::for_tests(root.path().join("auth.db")),
            cors_origins: vec![HeaderValue::from_static("http://localhost:5000")],
        });
        (root, app, id)
    }

    async fn request_json(
        app: &Router,
        request: axum::http::Request<Body>,
        status: StatusCode,
    ) -> serde_json::Value {
        let response = app.clone().oneshot(request).await.unwrap();
        assert_eq!(response.status(), status);
        serde_json::from_slice(&response.into_body().collect().await.unwrap().to_bytes()).unwrap()
    }

    #[tokio::test]
    async fn 旧库混合收藏保留原来源且只能幂等取消当前账号的百度收藏() {
        let root = tempdir().unwrap();
        let path = root.path().join("auth.db");
        // 用旧版来源约束建库，写入历史记录后按版本 5 重新启动服务。
        let db = crate::auth::open_connection(&path).unwrap();
        db.execute_batch(
            &crate::favorites::SCHEMA.replace("'local', 'quark'", "'local', 'quark', 'baidu'"),
        )
        .unwrap();
        let auth = AuthService::for_tests(path);
        db.execute_batch(
            "INSERT INTO users(username,password_hash,created_at) VALUES ('other','hash',0);
             INSERT INTO favorites(user_id,category,source,media_id,title,created_at) VALUES
             (1,'cloud_video','baidu','123','旧视频',1),
             (2,'cloud_video','baidu','123','他人视频',1),
             (1,'cloud_video','quark','123','夸克视频',2);",
        )
        .unwrap();
        let cloud = crate::quark::QuarkCloud::with_cached_items_for_tests(vec![
            crate::cloud::CloudMediaItem {
                id: "123".into(),
                file_name: "夸克视频.mp4".into(),
                kind: CloudMediaKind::Video,
                size_bytes: 10,
                modified_at: 0,
            },
        ])
        .await;
        let (_root, app, id) = test_app_in(root, Some(CloudSource::Quark(cloud)));
        assert_eq!(
            db.pragma_query_value(None, "user_version", |r| r.get::<_, i64>(0))
                .unwrap(),
            5
        );
        db.execute(
            "INSERT INTO favorites(user_id,category,source,media_id,title,created_at)
             VALUES (1,'early_learning','local',?1,'颜色',3)",
            [id],
        )
        .unwrap();
        let request = Request::builder()
            .uri("/api/v1/favorites")
            .body(Body::empty())
            .unwrap();
        let json = request_json(&app, request, StatusCode::OK).await;
        let items = json["items"].as_array().unwrap();
        assert_eq!(items.len(), 3);
        assert_eq!(items[0]["source"], "local");
        assert_eq!(items[0]["available"], true);
        assert_eq!(items[1]["source"], "quark");
        assert_eq!(items[1]["available"], true);
        assert_eq!(items[2]["source"], "baidu");
        assert_eq!(items[2]["title"], "旧视频");
        assert_eq!(items[2]["available"], false);
        assert_eq!(items[2].get("coverUrl"), Some(&serde_json::Value::Null));

        for _ in 0..2 {
            let request = Request::builder()
                .method(Method::POST)
                .uri("/api/v1/favorites")
                .header(CONTENT_TYPE, "application/json")
                .body(Body::from(r#"{"category":"cloud_video","source":"baidu","mediaId":"123","isFavorite":false}"#))
                .unwrap();
            let json = request_json(&app, request, StatusCode::OK).await;
            assert_eq!(json["isFavorite"], false);
            let current = auth.list_favorites(1).await.unwrap();
            assert_eq!(current.len(), 2);
            assert_eq!(current[0].source, "local");
            assert_eq!(current[1].source, "quark");
            let other = auth.list_favorites(2).await.unwrap();
            assert_eq!(other.len(), 1);
            assert_eq!(other[0].title, "他人视频");
        }
    }

    #[tokio::test]
    async fn 新增收藏区分无效百度来源与未启用的夸克() {
        let (_root, app, _) = test_app();
        for (source, status, code) in [
            ("baidu", StatusCode::BAD_REQUEST, "invalid_favorite"),
            ("quark", StatusCode::CONFLICT, "source_changed"),
        ] {
            let payload = serde_json::json!({
                "category":"cloud_video", "source":source, "mediaId":"123", "isFavorite":true
            });
            let request = Request::builder()
                .method(Method::POST)
                .uri("/api/v1/favorites")
                .header(CONTENT_TYPE, "application/json")
                .body(Body::from(payload.to_string()))
                .unwrap();
            let json = request_json(&app, request, status).await;
            assert_eq!(json["error"]["code"], code);
        }
    }

    #[tokio::test]
    async fn 评论列表计数和发送均拒绝百度来源() {
        let (_root, app, _) = test_app();
        for path in ["/api/v1/comments", "/api/v1/comments/count"] {
            let request = Request::builder()
                .uri(format!(
                    "{path}?category=cloud_photo&source=baidu&mediaId=123"
                ))
                .body(Body::empty())
                .unwrap();
            let json = request_json(&app, request, StatusCode::BAD_REQUEST).await;
            assert_eq!(json["error"]["code"], "invalid_comment_query");
        }
        let payload = serde_json::json!({
            "category":"cloud_photo", "source":"baidu", "mediaId":"123",
            "content":"这张照片真好看", "requestId":"comment-123"
        });
        let request = Request::builder()
            .method(Method::POST)
            .uri("/api/v1/comments")
            .header(CONTENT_TYPE, "application/json")
            .body(Body::from(payload.to_string()))
            .unwrap();
        let json = request_json(&app, request, StatusCode::BAD_REQUEST).await;
        assert_eq!(json["error"]["code"], "invalid_comment");
    }

    #[tokio::test]
    async fn 云端收藏和评论区分目录缺失分类错配和来源变化() {
        let cloud = crate::quark::QuarkCloud::with_cached_items_for_tests(vec![
            crate::cloud::CloudMediaItem {
                id: "photo".into(),
                file_name: "照片.jpg".into(),
                size_bytes: 1024,
                modified_at: 1_700_000_000,
                kind: CloudMediaKind::Photo,
            },
        ])
        .await;
        let (_root, app, _) = test_app_with_cloud(Some(CloudSource::Quark(cloud)));
        let (_disabled_root, disabled, _) = test_app();
        for (router, id, status, code) in [
            (&app, "missing", StatusCode::NOT_FOUND, "media_not_found"),
            (&app, "photo", StatusCode::NOT_FOUND, "media_not_found"),
            (&disabled, "photo", StatusCode::CONFLICT, "source_changed"),
        ] {
            for (endpoint, mut payload) in [
                ("favorites", serde_json::json!({"isFavorite":true})),
                (
                    "comments",
                    serde_json::json!({"content":"一起看","requestId":"check-media-id"}),
                ),
            ] {
                payload["category"] = "cloud_video".into();
                payload["source"] = "quark".into();
                payload["mediaId"] = id.into();
                let request = Request::builder()
                    .method(Method::POST)
                    .uri(format!("/api/v1/{endpoint}"))
                    .header(CONTENT_TYPE, "application/json")
                    .body(Body::from(payload.to_string()))
                    .unwrap();
                let json = request_json(router, request, status).await;
                assert_eq!(json["error"]["code"], code);
            }
        }
    }

    #[tokio::test]
    async fn 云端收藏校验视频图片分类并按账号隔离() {
        let cloud = crate::quark::QuarkCloud::with_cached_items_for_tests(vec![
            crate::cloud::CloudMediaItem {
                id: "video".into(),
                file_name: "视频.mp4".into(),
                size_bytes: 10,
                modified_at: 0,
                kind: CloudMediaKind::Video,
            },
            crate::cloud::CloudMediaItem {
                id: "photo".into(),
                file_name: "照片.jpg".into(),
                size_bytes: 10,
                modified_at: 0,
                kind: CloudMediaKind::Photo,
            },
        ])
        .await;
        let (root, app, _) = test_app_with_cloud(Some(CloudSource::Quark(cloud)));
        for (category, id, status) in [
            ("cloud_video", "video", StatusCode::OK),
            ("cloud_photo", "photo", StatusCode::OK),
            ("cloud_photo", "video", StatusCode::NOT_FOUND),
        ] {
            let value = serde_json::json!({"category":category,"source":"quark","mediaId":id,"isFavorite":true});
            let response = app
                .clone()
                .oneshot(
                    Request::builder()
                        .method(Method::POST)
                        .uri("/api/v1/favorites")
                        .header(CONTENT_TYPE, "application/json")
                        .body(Body::from(value.to_string()))
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), status);
        }
        let auth = AuthService::initialize(
            root.path().join("auth.db"),
            "second".into(),
            "test-only-password".into(),
            std::time::Duration::from_secs(3600),
        )
        .await
        .unwrap();
        let session = auth
            .login("second".into(), "test-only-password".into())
            .await
            .unwrap()
            .unwrap();
        let response = app
            .clone()
            .oneshot(
                axum::http::Request::builder()
                    .uri("/api/v1/favorites")
                    .header(AUTHORIZATION, format!("Bearer {}", session.token))
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        let json: serde_json::Value =
            serde_json::from_slice(&response.into_body().collect().await.unwrap().to_bytes())
                .unwrap();
        assert_eq!(json["items"], serde_json::json!([]));
        let response = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/favorites")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        let json: serde_json::Value =
            serde_json::from_slice(&response.into_body().collect().await.unwrap().to_bytes())
                .unwrap();
        assert_eq!(json["items"].as_array().unwrap().len(), 2);
        assert!(
            json["items"]
                .as_array()
                .unwrap()
                .iter()
                .all(|item| item["source"] == "quark" && item["available"] == true)
        );
    }

    pub(crate) fn assert_cloud_cache(response: &Response, policy: &str) {
        assert_eq!(response.headers()[CACHE_CONTROL], policy);
        let vary = response
            .headers()
            .get_all(VARY)
            .iter()
            .map(|v| v.to_str().unwrap())
            .collect::<Vec<_>>()
            .join(",")
            .to_lowercase();
        for name in ["authorization", "cookie", "origin"] {
            assert!(vary.split(',').any(|v| v.trim() == name), "{vary}");
        }
    }

    #[test]
    fn 条件标签弱比较保留引号内逗号且过滤非法缩略图头() {
        assert!(if_none_match_matches(r#""old", W/"a,b" "#, r#""a,b""#));
        assert!(!if_none_match_matches(r#"W/"a,b", "c""#, r#""b""#));
        assert!(!if_none_match_matches(r#""ABC""#, r#"W/"abc""#));
        let mut headers = HeaderMap::new();
        for value in [&b"a\tb"[..], &[0x80], &[b'x'; 513]] {
            headers.insert(IF_NONE_MATCH, HeaderValue::from_bytes(value).unwrap());
            assert_eq!(conditional_header(&headers, IF_NONE_MATCH), None);
        }
    }

    #[tokio::test]
    async fn 云端视频和照片列表的_get_与_head_命中后只保留缓存头() {
        let cloud = crate::quark::QuarkCloud::with_cached_items_for_tests(vec![]).await;
        let (_root, app, _) = test_app_with_cloud(Some(CloudSource::Quark(cloud)));
        for path in ["/api/v1/cloud/videos", "/api/v1/cloud/photos"] {
            let initial = app
                .clone()
                .oneshot(Request::builder().uri(path).body(Body::empty()).unwrap())
                .await
                .unwrap();
            assert_eq!(initial.status(), StatusCode::OK);
            let tag = &initial.headers()[ETAG];
            for method in [Method::GET, Method::HEAD] {
                let request = Request::builder()
                    .method(method.clone())
                    .uri(path)
                    .header(IF_NONE_MATCH, tag)
                    .body(Body::empty())
                    .unwrap();
                let hit = app.clone().oneshot(request).await.unwrap();
                assert_eq!(hit.status(), StatusCode::NOT_MODIFIED);
                assert_eq!(hit.headers()[ETAG], tag);
                assert_cloud_cache(&hit, "private, no-cache");
                for name in [CONTENT_LENGTH, CONTENT_TYPE, CONTENT_RANGE, ACCEPT_RANGES] {
                    assert!(
                        !hit.headers().contains_key(&name),
                        "{method} {path} 含 {name}"
                    );
                }
                assert!(
                    hit.into_body()
                        .collect()
                        .await
                        .unwrap()
                        .to_bytes()
                        .is_empty()
                );
            }
        }
    }

    #[tokio::test]
    async fn 云端列表条件命中空体且重启后旧标签失效() {
        let mut previous = String::new();
        for _ in 0..2 {
            let cloud = crate::quark::QuarkCloud::with_cached_items_for_tests(vec![]).await;
            let (_root, app, _) = test_app_with_cloud(Some(CloudSource::Quark(cloud)));
            let request = |tag: &str| {
                Request::builder()
                    .uri("/api/v1/cloud/videos")
                    .header(IF_NONE_MATCH, tag)
                    .body(Body::empty())
                    .unwrap()
            };
            let response = app.clone().oneshot(request(&previous)).await.unwrap();
            assert_eq!(response.status(), StatusCode::OK);
            assert_cloud_cache(&response, "private, no-cache");
            let tag = response.headers()[ETAG].to_str().unwrap();
            let nonce = tag
                .strip_prefix("W/\"cloud-video-")
                .unwrap()
                .strip_suffix("-1-1-0-1\"")
                .unwrap();
            assert_eq!(nonce.len(), 16);
            assert!(nonce.bytes().all(|c| c.is_ascii_hexdigit()));
            assert_ne!(tag, previous);
            for value in [
                tag.to_owned(),
                format!("\"a,b\",  {} , \"later\"", &tag[2..]),
                "*".into(),
            ] {
                let hit = app.clone().oneshot(request(&value)).await.unwrap();
                assert_eq!(hit.status(), StatusCode::NOT_MODIFIED);
                assert_eq!(hit.headers()[ETAG], tag);
                assert_cloud_cache(&hit, "private, no-cache");
                assert!(
                    hit.into_body()
                        .collect()
                        .await
                        .unwrap()
                        .to_bytes()
                        .is_empty()
                );
            }
            previous = tag.to_owned();
        }
    }

    #[tokio::test]
    async fn 微信与手机媒体按文件名时间混排且保留网盘原名和资源标识() {
        use CloudMediaKind::{Photo, Video};
        let entries = [
            (Video, "v1", "VID_20261219_164416.mp4"),
            (Video, "v2", "video_1797669857822.mp4"),
            (Video, "v3", "VID_20261219_164418.mp4"),
            (Photo, "p1", "IMG_20261219_170928.jpg"),
            (Photo, "p2", "微信图片_20261219170929_466_53.jpg"),
            (Photo, "p3", "IMG_20261219_170930.jpg"),
        ]
        .into_iter()
        .map(|(kind, id, name)| crate::cloud::CloudMediaItem {
            id: id.into(),
            file_name: name.into(),
            size_bytes: 10,
            modified_at: 42,
            kind,
        })
        .collect();
        let cloud = crate::quark::QuarkCloud::with_cached_items_for_tests(entries).await;
        let (_root, app, _) = test_app_with_cloud(Some(CloudSource::Quark(cloud)));

        for (path, ids, original, display) in [
            (
                "/api/v1/cloud/videos",
                ["v3", "v2", "v1"],
                "video_1797669857822.mp4",
                "VID_20261219_164417_822.mp4",
            ),
            (
                "/api/v1/cloud/photos",
                ["p3", "p2", "p1"],
                "微信图片_20261219170929_466_53.jpg",
                "IMG_20261219_170929_466_53.jpg",
            ),
        ] {
            let response = app
                .clone()
                .oneshot(Request::builder().uri(path).body(Body::empty()).unwrap())
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::OK);
            let body = response.into_body().collect().await.unwrap().to_bytes();
            let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
            let items = json["items"].as_array().unwrap();
            assert_eq!(
                items
                    .iter()
                    .map(|item| item["id"].as_str().unwrap())
                    .collect::<Vec<_>>(),
                ids
            );
            assert_eq!(items[1]["title"], original);
            assert_eq!(items[1]["fileName"], display);
            assert_eq!(items[1]["modifiedAt"], 42);
            assert_eq!(items[1]["source"], "quark");
            assert_eq!(items[1]["directContentUrl"], items[1]["contentUrl"]);
            assert!(items[1].get("edgeContentUrl").is_none());
            assert_eq!(
                items[1]["androidDirectLeaseUrl"],
                format!("/api/v1/cloud/media/{}/android-direct-lease", ids[1])
            );
            assert_eq!(
                items[1]["contentUrl"],
                format!("/api/v1/cloud/media/{}/content", ids[1])
            );
            assert_eq!(items[0]["title"], items[0]["fileName"]);
            assert_eq!(items[2]["title"], items[2]["fileName"]);
        }
    }

    #[tokio::test]
    async fn 云端列表返回真实互动计数且数据库读取失败时回退为零() {
        let cloud = crate::quark::QuarkCloud::with_cached_items_for_tests(vec![
            crate::cloud::CloudMediaItem {
                id: "video".into(),
                file_name: "视频.mp4".into(),
                size_bytes: 10,
                modified_at: 0,
                kind: CloudMediaKind::Video,
            },
        ])
        .await;
        let (root, app, _) = test_app_with_cloud(Some(CloudSource::Quark(cloud)));

        let list = |tag: &str| {
            Request::builder()
                .uri("/api/v1/cloud/videos")
                .header(IF_NONE_MATCH, tag)
                .body(Body::empty())
                .unwrap()
        };
        let mut tag = app
            .clone()
            .oneshot(list("\"unknown\""))
            .await
            .unwrap()
            .headers()[ETAG]
            .clone();
        let favorite = |enabled| {
            serde_json::json!({
                "category":"cloud_video", "source":"quark", "mediaId":"video", "isFavorite":enabled
            })
        };
        let comment = serde_json::json!({
            "category":"cloud_video", "source":"quark", "mediaId":"video", "content":"一起看", "requestId":"cloud-count-comment"
        });
        for (payload, expected) in [
            (favorite(true), Some((1, 0))),
            (favorite(true), None),
            (favorite(false), Some((0, 0))),
            (favorite(false), None),
            (favorite(true), Some((1, 0))),
            (comment.clone(), Some((1, 1))),
            (comment, None),
        ] {
            let endpoint = if payload.get("isFavorite").is_some() {
                "/api/v1/favorites"
            } else {
                "/api/v1/comments"
            };
            let response = app
                .clone()
                .oneshot(
                    Request::builder()
                        .method(Method::POST)
                        .uri(endpoint)
                        .header(CONTENT_TYPE, "application/json")
                        .body(Body::from(payload.to_string()))
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::OK);
            let response = app
                .clone()
                .oneshot(list(tag.to_str().unwrap()))
                .await
                .unwrap();
            assert_cloud_cache(&response, "private, no-cache");
            if let Some((favorites, comments)) = expected {
                assert_eq!(response.status(), StatusCode::OK);
                assert_ne!(tag, response.headers()[ETAG]);
                tag = response.headers()[ETAG].clone();
                let body: serde_json::Value = serde_json::from_slice(
                    &response.into_body().collect().await.unwrap().to_bytes(),
                )
                .unwrap();
                assert_eq!(body["items"][0]["favoriteCount"], favorites);
                assert_eq!(body["items"][0]["commentCount"], comments);
            } else {
                assert_eq!(response.status(), StatusCode::NOT_MODIFIED);
                assert_eq!(response.headers()[ETAG], tag);
            }
        }
        crate::auth::open_connection(&root.path().join("auth.db"))
            .unwrap()
            .execute_batch("DROP TABLE comments")
            .unwrap();
        let response = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/cloud/videos")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        assert_cloud_cache(&response, "no-store");
        assert!(!response.headers().contains_key(ETAG));
        let body: serde_json::Value =
            serde_json::from_slice(&response.into_body().collect().await.unwrap().to_bytes())
                .unwrap();
        assert_eq!(body["items"][0]["favoriteCount"], 0);
        assert_eq!(body["items"][0]["commentCount"], 0);
    }

    #[tokio::test]
    async fn 收藏接口认证校验幂等与取消闭环() {
        let (_root, app, id) = test_app();
        for method in [Method::GET, Method::POST] {
            let response = app
                .clone()
                .oneshot(
                    axum::http::Request::builder()
                        .method(method)
                        .uri("/api/v1/favorites")
                        .body(Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
        }
        let payload = serde_json::json!({"category":"early_learning", "source":"local", "mediaId":id, "isFavorite":true});
        for (value, status) in [
            (
                serde_json::json!({"userId":2,"category":"early_learning","source":"local","mediaId":id,"isFavorite":true}),
                StatusCode::UNPROCESSABLE_ENTITY,
            ),
            (
                serde_json::json!({"category":"invalid","source":"local","mediaId":id,"isFavorite":true}),
                StatusCode::UNPROCESSABLE_ENTITY,
            ),
            (
                serde_json::json!({"category":"early_learning","source":"quark","mediaId":id,"isFavorite":true}),
                StatusCode::BAD_REQUEST,
            ),
            (
                serde_json::json!({"category":"early_learning","source":"local","mediaId":"../x","isFavorite":true}),
                StatusCode::BAD_REQUEST,
            ),
            (
                serde_json::json!({"category":"early_learning","source":"local","mediaId":"missing","isFavorite":true}),
                StatusCode::NOT_FOUND,
            ),
            (payload.clone(), StatusCode::OK),
            (payload.clone(), StatusCode::OK),
        ] {
            let response = app
                .clone()
                .oneshot(
                    Request::builder()
                        .method(Method::POST)
                        .uri("/api/v1/favorites")
                        .header(CONTENT_TYPE, "application/json")
                        .body(Body::from(value.to_string()))
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), status);
        }
        let response = app
            .clone()
            .oneshot(
                axum::http::Request::builder()
                    .uri("/api/v1/favorites")
                    .header(COOKIE, format!("bobo_session={TEST_SESSION_TOKEN}"))
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.headers()[CACHE_CONTROL], "no-store");
        let json: serde_json::Value =
            serde_json::from_slice(&response.into_body().collect().await.unwrap().to_bytes())
                .unwrap();
        assert_eq!(json["items"].as_array().unwrap().len(), 1);
        assert_eq!(json["items"][0]["title"], "颜色");
        assert_eq!(json["items"][0]["available"], true);
        for media_id in [id.as_str(), "already-deleted"] {
            let value = serde_json::json!({"category":"early_learning","source":"local","mediaId":media_id,"isFavorite":false});
            let response = app
                .clone()
                .oneshot(
                    Request::builder()
                        .method(Method::POST)
                        .uri("/api/v1/favorites")
                        .header(CONTENT_TYPE, "application/json")
                        .body(Body::from(value.to_string()))
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::OK);
        }
        let response = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/favorites")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        let json: serde_json::Value =
            serde_json::from_slice(&response.into_body().collect().await.unwrap().to_bytes())
                .unwrap();
        assert!(json["items"].as_array().unwrap().is_empty());
    }

    #[tokio::test]
    async fn 昵称接口需要登录且仅允许修改当前用户昵称() {
        let (_root, app, _) = test_app();
        let anonymous = app
            .clone()
            .oneshot(
                axum::http::Request::builder()
                    .method(Method::POST)
                    .uri("/api/v1/auth/profile")
                    .header(CONTENT_TYPE, "application/json")
                    .body(Body::from(r#"{"nickname":"新昵称"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(anonymous.status(), StatusCode::UNAUTHORIZED);
        for value in [
            serde_json::json!({"nickname": " "}),
            serde_json::json!({"nickname": "字".repeat(25)}),
            serde_json::json!({"nickname": "a\nb"}),
        ] {
            let response = app
                .clone()
                .oneshot(
                    Request::builder()
                        .method(Method::POST)
                        .uri("/api/v1/auth/profile")
                        .header(CONTENT_TYPE, "application/json")
                        .body(Body::from(value.to_string()))
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::BAD_REQUEST);
        }
        let impersonation = app
            .clone()
            .oneshot(
                Request::builder()
                    .method(Method::POST)
                    .uri("/api/v1/auth/profile")
                    .header(CONTENT_TYPE, "application/json")
                    .body(Body::from(r#"{"nickname":"新昵称","id":2}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(impersonation.status(), StatusCode::UNPROCESSABLE_ENTITY);
        // Cookie 和 Bearer 两种认证方式均由同一会话中间件确定用户。
        let response = app
            .clone()
            .oneshot(
                axum::http::Request::builder()
                    .method(Method::POST)
                    .uri("/api/v1/auth/profile")
                    .header(COOKIE, format!("bobo_session={TEST_SESSION_TOKEN}"))
                    .header(CONTENT_TYPE, "application/json")
                    .body(Body::from(r#"{"nickname":" 小菠萝 "}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()[CACHE_CONTROL], "no-store");
        let session = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/auth/session")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        let json: serde_json::Value =
            serde_json::from_slice(&session.into_body().collect().await.unwrap().to_bytes())
                .unwrap();
        assert_eq!(json["user"]["username"], "yxb");
        assert_eq!(json["user"]["nickname"], "小菠萝");
    }

    #[tokio::test]
    async fn 媒体接口拒绝未登录请求() {
        let (_root, app, _) = test_app();
        let response = app
            .oneshot(
                axum::http::Request::builder()
                    .uri("/api/v1/videos")
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应完成");

        assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
        assert_eq!(
            response.headers()[WWW_AUTHENTICATE],
            "Bearer realm=\"bobo-learning\""
        );
    }

    #[tokio::test]
    async fn 登录_cookie_访问与退出形成完整会话链路() {
        let (_root, app, _) = test_app();
        let bad_login = app
            .clone()
            .oneshot(
                axum::http::Request::builder()
                    .method(Method::POST)
                    .uri("/api/v1/auth/login")
                    .header(CONTENT_TYPE, "application/json")
                    .body(Body::from(r#"{"username":"yxb","password":"wrong"}"#))
                    .expect("请求应创建成功"),
            )
            .await
            .expect("错误登录请求应完成");
        assert_eq!(bad_login.status(), StatusCode::UNAUTHORIZED);

        let login = app
            .clone()
            .oneshot(
                axum::http::Request::builder()
                    .method(Method::POST)
                    .uri("/api/v1/auth/login")
                    .header(CONTENT_TYPE, "application/json")
                    .body(Body::from(
                        r#"{"username":"yxb","password":"test-password"}"#,
                    ))
                    .expect("请求应创建成功"),
            )
            .await
            .expect("登录请求应完成");
        assert_eq!(login.status(), StatusCode::OK);
        let cookie = login.headers()[SET_COOKIE]
            .to_str()
            .expect("Cookie 应是文本")
            .split(';')
            .next()
            .expect("Cookie 应包含键值")
            .to_owned();
        assert!(
            login.headers()[SET_COOKIE]
                .to_str()
                .unwrap()
                .contains("HttpOnly")
        );
        assert!(
            login.headers()[SET_COOKIE]
                .to_str()
                .unwrap()
                .contains("Secure")
        );
        let login_body = login
            .into_body()
            .collect()
            .await
            .expect("登录响应应读取成功")
            .to_bytes();
        let login_json: serde_json::Value =
            serde_json::from_slice(&login_body).expect("登录响应应为 JSON");
        assert_eq!(login_json["user"]["username"], "yxb");
        assert_eq!(
            login_json["accessToken"].as_str().unwrap().len(),
            64,
            "应签发随机会话令牌"
        );

        let list = app
            .clone()
            .oneshot(
                axum::http::Request::builder()
                    .uri("/api/v1/videos")
                    .header(COOKIE, &cookie)
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("Cookie 访问应完成");
        assert_eq!(list.status(), StatusCode::OK);

        let logout = app
            .clone()
            .oneshot(
                axum::http::Request::builder()
                    .method(Method::POST)
                    .uri("/api/v1/auth/logout")
                    .header(COOKIE, &cookie)
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("退出请求应完成");
        assert_eq!(logout.status(), StatusCode::NO_CONTENT);
        assert!(
            logout.headers()[SET_COOKIE]
                .to_str()
                .unwrap()
                .contains("Max-Age=0")
        );

        let after_logout = app
            .oneshot(
                axum::http::Request::builder()
                    .uri("/api/v1/videos")
                    .header(COOKIE, cookie)
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("退出后的访问应完成");
        assert_eq!(after_logout.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn 返回有序视频列表() {
        let (_root, app, id) = test_app();
        let response = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/videos")
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应成功");
        assert_eq!(response.status(), StatusCode::OK);
        let body = response
            .into_body()
            .collect()
            .await
            .expect("响应体应读取成功")
            .to_bytes();
        let text = String::from_utf8(body.to_vec()).expect("响应应为 UTF-8");
        assert!(text.contains(&id));
        assert!(text.contains("颜色"));
        assert!(text.contains("\"folderPath\":\"课程\""));
        assert!(text.contains("coverUrl"));
        assert!(text.contains("\"hlsUrl\":null"));
        assert!(text.contains("\"hlsStatus\":\"pending\""));
    }

    #[tokio::test]
    async fn 就绪_hls_清单与分片使用正确类型和长期缓存() {
        let root = tempdir().expect("临时目录应创建成功");
        let media = root.path().join("media");
        fs::create_dir_all(media.join("课程")).expect("媒体目录应创建成功");
        fs::write(media.join("课程/颜色.mp4"), b"0123456789").expect("视频应写入成功");
        fs::write(media.join("课程/颜色.png"), b"cover").expect("封面应写入成功");
        let report = scan_media(&media).expect("媒体扫描应成功");
        let id = report.catalog.entries()[0].id.clone();
        let catalog = CatalogStore::new(report.catalog);
        let updates = root.path().join("updates");
        fs::create_dir_all(&updates).expect("升级包目录应创建成功");
        let (_stop_tx, stop_rx) = watch::channel(false);
        let (hls, _worker) =
            HlsManager::start(root.path().join("hls-cache"), "ffmpeg".into(), 4, stop_rx)
                .expect("HLS 管理器应创建成功");
        hls.publish_test_asset(&id, "version-1")
            .await
            .expect("测试 HLS 资源应发布成功");
        let app = build_router(AppState {
            catalog,
            hls,
            update_dir: updates,
            cloud: None,
            auth: AuthService::for_tests(root.path().join("auth.db")),
            cors_origins: vec![HeaderValue::from_static("http://localhost:5000")],
        });

        let list_response = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/videos")
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应成功");
        let list_body = list_response
            .into_body()
            .collect()
            .await
            .expect("响应体应读取成功")
            .to_bytes();
        let list_text = String::from_utf8(list_body.to_vec()).expect("响应应为 UTF-8");
        assert!(list_text.contains("\"hlsStatus\":\"ready\""));
        assert!(list_text.contains(&format!("/api/v1/videos/{id}/hls/version-1/index.m3u8")));

        let playlist_response = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri(format!("/api/v1/videos/{id}/hls/version-1/index.m3u8"))
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应成功");
        assert_eq!(playlist_response.status(), StatusCode::OK);
        assert_eq!(
            playlist_response.headers()[CONTENT_TYPE],
            "application/vnd.apple.mpegurl"
        );
        assert_eq!(
            playlist_response.headers()[CACHE_CONTROL],
            "private, max-age=31536000, immutable"
        );

        let segment_response = app
            .oneshot(
                Request::builder()
                    .uri(format!("/api/v1/videos/{id}/hls/version-1/seg_00000.m4s"))
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应成功");
        assert_eq!(segment_response.status(), StatusCode::OK);
        assert_eq!(
            segment_response.headers()[CONTENT_TYPE],
            "video/iso.segment"
        );
    }

    #[tokio::test]
    async fn 分类资产重启后保持原播放地址且支持封面与分片范围请求() {
        let temporary = tempdir().unwrap();
        let root = temporary.path().canonicalize().unwrap();
        let legacy = crate::hls_migration::tests::create_legacy(&root, "早教/佩奇 英语/第一集.mp4");
        let id = crate::discovery::stable_id("早教/佩奇 英语/第一集.mp4");
        let target = crate::asset_layout::grouped_video_dir(&root, "早教/佩奇 英语", &id).unwrap();
        fs::create_dir_all(target.parent().unwrap()).unwrap();
        fs::rename(legacy.parent().unwrap(), &target).unwrap();
        let (entries, warnings) = crate::discovery::scan_published_assets(&root).unwrap();
        assert!(warnings.is_empty());
        let catalog = CatalogStore::new(crate::discovery::Catalog::new(entries));
        let (_stop_tx, stop_rx) = watch::channel(false);
        let (hls, _worker) =
            HlsManager::start(root.clone(), "不存在的转码器".into(), 0, stop_rx).unwrap();
        hls.restore_published_entries(catalog.snapshot().await.entries())
            .await;
        hls.enqueue_entries(catalog.snapshot().await.entries())
            .await;
        let app = build_router(AppState {
            catalog: catalog.clone(),
            hls,
            update_dir: root.join("updates"),
            cloud: None,
            auth: AuthService::for_tests(root.join("auth.db")),
            cors_origins: vec![HeaderValue::from_static("http://localhost:5000")],
        });
        let playlist_url = format!("/api/v1/videos/{id}/hls/version-1/index.m3u8");
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/videos")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        let body = response.into_body().collect().await.unwrap().to_bytes();
        let text = String::from_utf8(body.to_vec()).unwrap();
        assert!(text.contains(&playlist_url));
        assert!(text.contains("\"hlsStatus\":\"ready\""));
        assert!(text.contains("早教/佩奇 英语"));
        for url in [&playlist_url, &format!("/api/v1/videos/{id}/cover")] {
            let response = app
                .clone()
                .oneshot(Request::builder().uri(url).body(Body::empty()).unwrap())
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::OK);
            assert!(
                !response
                    .into_body()
                    .collect()
                    .await
                    .unwrap()
                    .to_bytes()
                    .is_empty()
            );
        }
        let segment_url = format!("/api/v1/videos/{id}/hls/version-1/seg_00000.m4s");
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri(&segment_url)
                    .header(RANGE, "bytes=0-3")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(
            response
                .into_body()
                .collect()
                .await
                .unwrap()
                .to_bytes()
                .len(),
            4
        );
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri(&playlist_url)
                    .method(Method::HEAD)
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        fs::remove_dir_all(root.join("早教")).unwrap();
        catalog
            .replace(crate::discovery::Catalog::new(
                crate::discovery::scan_published_assets(&root).unwrap().0,
            ))
            .await;
        let response = app
            .oneshot(
                Request::builder()
                    .uri(&segment_url)
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn 视频接口支持_range_与_head() {
        let (_root, app, id) = test_app();
        let range_response = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri(format!("/api/v1/videos/{id}/stream"))
                    .header(RANGE, "bytes=2-5")
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应成功");
        assert_eq!(range_response.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(range_response.headers()[CONTENT_RANGE], "bytes 2-5/10");
        assert_eq!(range_response.headers()["x-accel-buffering"], "no");
        let body = range_response
            .into_body()
            .collect()
            .await
            .expect("响应体应读取成功")
            .to_bytes();
        assert_eq!(&body[..], b"2345");

        let head_response = app
            .oneshot(
                Request::builder()
                    .method(Method::HEAD)
                    .uri(format!("/api/v1/videos/{id}/stream"))
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应成功");
        assert_eq!(head_response.status(), StatusCode::OK);
        assert_eq!(head_response.headers()[CONTENT_LENGTH], "10");
    }

    #[tokio::test]
    async fn 未知视频和未知_api_返回中文_json_错误() {
        let (_root, app, _) = test_app();
        let video_response = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/videos/missing/stream")
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应成功");
        assert_eq!(video_response.status(), StatusCode::NOT_FOUND);

        let api_response = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/unknown")
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应成功");
        assert_eq!(api_response.status(), StatusCode::NOT_FOUND);
        assert_eq!(api_response.headers()[CONTENT_TYPE], "application/json");
    }

    #[tokio::test]
    async fn 云端网盘未启用时返回中文_503() {
        let (_root, app, _) = test_app();
        let response = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/cloud/videos")
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应成功");

        assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
        let body = response
            .into_body()
            .collect()
            .await
            .expect("响应体应读取成功")
            .to_bytes();
        let text = String::from_utf8(body.to_vec()).expect("响应应为 UTF-8");
        assert!(text.contains("云端网盘内容尚未启用"));
        let json: serde_json::Value = serde_json::from_str(&text).unwrap();
        assert_eq!(json["error"]["code"], "cloud_disabled");
    }

    #[tokio::test]
    async fn 夸克并发分片响应保持顺序与_range_响应头() {
        let response = proxy_cloud_content_response(CloudContentResponse::Streamed {
            stream: Box::pin(stream::iter([
                Ok(Bytes::from_static(b"23")),
                Ok(Bytes::from_static(b"45")),
            ])),
            status: reqwest::StatusCode::PARTIAL_CONTENT,
            content_length: 4,
            content_range: Some("bytes 2-5/10".to_owned()),
            content_type: Some("video/mp4".to_owned()),
        });

        assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(response.headers()[CONTENT_RANGE], "bytes 2-5/10");
        assert_eq!(response.headers()[CONTENT_LENGTH], "4");
        assert_eq!(response.headers()[ACCEPT_RANGES], "bytes");
        assert_eq!(response.headers()[CONTENT_TYPE], "video/mp4");
        let body = response.into_body().collect().await.unwrap().to_bytes();
        assert_eq!(&body[..], b"2345");
    }

    #[test]
    fn 边缘租约发布有效可播放长度() {
        let value = serde_json::to_value(EdgeLeaseResponse {
            url: "https://example.quark.cn/video.mp4".to_owned(),
            puus: "temporary".to_owned(),
            playable_size_bytes: 117_531_144,
        })
        .unwrap();

        assert_eq!(value["playableSizeBytes"], 117_531_144);
        assert!(value.get("playable_size_bytes").is_none());
    }

    #[tokio::test]
    async fn 无法满足的_range_返回_416() {
        let (_root, app, id) = test_app();
        let response = app
            .oneshot(
                Request::builder()
                    .uri(format!("/api/v1/videos/{id}/stream"))
                    .header(RANGE, "bytes=20-30")
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应成功");

        assert_eq!(response.status(), StatusCode::RANGE_NOT_SATISFIABLE);
        assert_eq!(response.headers()[CONTENT_RANGE], "bytes */10");
    }

    #[tokio::test]
    async fn 跨域响应暴露播放器所需响应头() {
        let (_root, app, _) = test_app();
        let response = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/videos")
                    .header(ORIGIN, "http://localhost:5000")
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应成功");

        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(
            response.headers()[ACCESS_CONTROL_ALLOW_ORIGIN],
            "http://localhost:5000"
        );
        assert_eq!(
            response.headers()["access-control-allow-credentials"],
            "true"
        );
    }

    #[tokio::test]
    async fn 非_api_路径由独立服务返回中文_json_404() {
        let (_root, app, _) = test_app();
        let response = app
            .oneshot(
                Request::builder()
                    .uri("/lesson/colors")
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应成功");

        assert_eq!(response.status(), StatusCode::NOT_FOUND);
        assert_eq!(response.headers()[CONTENT_TYPE], "application/json");
    }

    #[tokio::test]
    async fn 无升级清单时返回_204() {
        let (_root, app, _) = test_app();
        let response = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/app-updates/latest")
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应成功");
        assert_eq!(response.status(), StatusCode::NO_CONTENT);
    }

    #[tokio::test]
    async fn 升级清单与安装包支持安全读取和_range() {
        let (root, app, _) = test_app();
        let updates = root.path().join("updates");
        fs::write(updates.join("bobo-learning-2.apk"), b"0123456789").expect("升级包应写入成功");
        fs::write(
            updates.join("latest.json"),
            r#"{
                "versionName":"0.2.0",
                "versionCode":2,
                "apkFile":"bobo-learning-2.apk",
                "sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                "sizeBytes":10,
                "releaseNotes":["升级测试"],
                "publishedAt":"2026-09-03T00:00:00Z"
            }"#,
        )
        .expect("升级清单应写入成功");

        let manifest_response = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/app-updates/latest")
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应成功");
        assert_eq!(manifest_response.status(), StatusCode::OK);
        assert_eq!(manifest_response.headers()[CACHE_CONTROL], "no-store");
        let manifest_body = manifest_response
            .into_body()
            .collect()
            .await
            .expect("清单响应应读取成功")
            .to_bytes();
        let manifest_text = String::from_utf8(manifest_body.to_vec()).expect("清单应为 UTF-8");
        assert!(manifest_text.contains("/api/v1/app-updates/packages/bobo-learning-2.apk"));
        assert!(!manifest_text.contains("apkFile"));

        let range_response = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/app-updates/packages/bobo-learning-2.apk")
                    .header(RANGE, "bytes=2-5")
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应成功");
        assert_eq!(range_response.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(
            range_response.headers()[CONTENT_TYPE],
            "application/vnd.android.package-archive"
        );
        assert_eq!(range_response.headers()[CONTENT_RANGE], "bytes 2-5/10");

        let stale_response = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/app-updates/packages/old.apk")
                    .body(Body::empty())
                    .expect("请求应创建成功"),
            )
            .await
            .expect("请求应成功");
        assert_eq!(stale_response.status(), StatusCode::NOT_FOUND);
    }
}
