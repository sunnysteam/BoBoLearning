use std::{
    env,
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, bail};
use axum::http::HeaderMap;
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use hmac::{Hmac, Mac};
use reqwest::Url;
use sha2::Sha256;

const DEFAULT_TICKET_TTL_SECS: u64 = 2 * 60 * 60;
const ORIGIN_SIGNATURE_SKEW_SECS: u64 = 60;

const TIMESTAMP_HEADER: &str = "x-bobo-edge-timestamp";
const NONCE_HEADER: &str = "x-bobo-edge-nonce";
const SIGNATURE_HEADER: &str = "x-bobo-edge-signature";

type HmacSha256 = Hmac<Sha256>;

/// Cloudflare Worker 与 Service 之间共享的签名配置。
///
/// 浏览器只获得带有效期的播放地址；Worker 访问内部解析接口时还需要再次签名，
/// 因而不能用播放器地址直接换取夸克临时凭据。
#[derive(Clone)]
pub struct EdgeRelay {
    inner: Arc<EdgeRelayInner>,
}

struct EdgeRelayInner {
    base_url: Url,
    shared_secret: Vec<u8>,
    ticket_ttl: Duration,
}

impl EdgeRelay {
    /// 未配置边缘地址时保持现有 134 代理链路；只配置一半则拒绝启动。
    pub fn from_env() -> Result<Option<Self>> {
        let base_url = optional_env("BOBO_EDGE_RELAY_BASE_URL");
        let shared_secret = optional_env("BOBO_EDGE_SHARED_SECRET");
        match (base_url, shared_secret) {
            (None, None) => Ok(None),
            (Some(_), None) => {
                bail!("已配置 BOBO_EDGE_RELAY_BASE_URL，但缺少 BOBO_EDGE_SHARED_SECRET")
            }
            (None, Some(_)) => {
                bail!("已配置 BOBO_EDGE_SHARED_SECRET，但缺少 BOBO_EDGE_RELAY_BASE_URL")
            }
            (Some(base_url), Some(shared_secret)) => {
                let ticket_ttl_secs = env::var("BOBO_EDGE_TICKET_TTL_SECS")
                    .ok()
                    .map(|value| {
                        value
                            .parse::<u64>()
                            .context("BOBO_EDGE_TICKET_TTL_SECS 必须是正整数")
                    })
                    .transpose()?
                    .unwrap_or(DEFAULT_TICKET_TTL_SECS);
                Self::new(
                    base_url,
                    shared_secret,
                    Duration::from_secs(ticket_ttl_secs),
                )
                .map(Some)
            }
        }
    }

    fn new(base_url: String, shared_secret: String, ticket_ttl: Duration) -> Result<Self> {
        let mut base_url =
            Url::parse(&base_url).context("BOBO_EDGE_RELAY_BASE_URL 不是有效 URL")?;
        if base_url.scheme() != "https" || base_url.host_str().is_none() {
            bail!("BOBO_EDGE_RELAY_BASE_URL 必须是完整 HTTPS 地址");
        }
        if base_url.query().is_some() || base_url.fragment().is_some() {
            bail!("BOBO_EDGE_RELAY_BASE_URL 不能包含查询参数或片段");
        }
        if shared_secret.len() < 32 {
            bail!("BOBO_EDGE_SHARED_SECRET 至少需要 32 个字节");
        }
        if ticket_ttl.is_zero() || ticket_ttl > Duration::from_secs(24 * 60 * 60) {
            bail!("BOBO_EDGE_TICKET_TTL_SECS 必须在 1 秒到 24 小时之间");
        }
        if !base_url.path().ends_with('/') {
            base_url.set_path(&format!("{}/", base_url.path()));
        }
        Ok(Self {
            inner: Arc::new(EdgeRelayInner {
                base_url,
                shared_secret: shared_secret.into_bytes(),
                ticket_ttl,
            }),
        })
    }

    /// 为一个媒体文件签发有时效的边缘播放地址。
    pub fn playback_url(&self, id: &str) -> Result<Url> {
        let now = unix_timestamp()?;
        let expires = now
            .checked_add(self.inner.ticket_ttl.as_secs())
            .context("边缘播放票据过期时间溢出")?;
        self.playback_url_at(id, expires)
    }

    fn playback_url_at(&self, id: &str, expires: u64) -> Result<Url> {
        let ticket = self.ticket_signature(id, expires);
        let mut url = self.inner.base_url.clone();
        url.path_segments_mut()
            .map_err(|_| anyhow::anyhow!("边缘播放地址不能作为层级 URL 使用"))?
            .pop_if_empty()
            .extend(["v", id]);
        url.query_pairs_mut()
            .append_pair("expires", &expires.to_string())
            .append_pair("ticket", &ticket);
        Ok(url)
    }

    /// 验证 Worker 对内部解析接口的短时签名，同时复核浏览器播放票据。
    pub fn verify_resolve_request(
        &self,
        id: &str,
        expires: u64,
        ticket: &str,
        force_refresh: bool,
        headers: &HeaderMap,
    ) -> bool {
        let Ok(now) = unix_timestamp() else {
            return false;
        };
        if expires < now || !self.verify_ticket(id, expires, ticket) {
            return false;
        }
        let Some(timestamp) =
            header_text(headers, TIMESTAMP_HEADER).and_then(|value| value.parse::<u64>().ok())
        else {
            return false;
        };
        if now.abs_diff(timestamp) > ORIGIN_SIGNATURE_SKEW_SECS {
            return false;
        }
        let Some(nonce) = header_text(headers, NONCE_HEADER) else {
            return false;
        };
        if !(8..=128).contains(&nonce.len())
            || !nonce
                .bytes()
                .all(|value| value.is_ascii_alphanumeric() || value == b'-' || value == b'_')
        {
            return false;
        }
        let Some(signature) = header_text(headers, SIGNATURE_HEADER) else {
            return false;
        };
        let canonical = resolve_canonical(id, expires, ticket, force_refresh, timestamp, nonce);
        self.verify_signature(canonical.as_bytes(), signature)
    }

    fn verify_ticket(&self, id: &str, expires: u64, ticket: &str) -> bool {
        let canonical = ticket_canonical(id, expires);
        self.verify_signature(canonical.as_bytes(), ticket)
    }

    fn ticket_signature(&self, id: &str, expires: u64) -> String {
        self.sign(ticket_canonical(id, expires).as_bytes())
    }

    fn verify_signature(&self, message: &[u8], encoded_signature: &str) -> bool {
        let Ok(signature) = URL_SAFE_NO_PAD.decode(encoded_signature) else {
            return false;
        };
        let Ok(mut mac) = HmacSha256::new_from_slice(&self.inner.shared_secret) else {
            return false;
        };
        mac.update(message);
        mac.verify_slice(&signature).is_ok()
    }

    fn sign(&self, message: &[u8]) -> String {
        let mut mac = HmacSha256::new_from_slice(&self.inner.shared_secret)
            .expect("HMAC-SHA256 接受任意长度密钥");
        mac.update(message);
        URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes())
    }
}

fn ticket_canonical(id: &str, expires: u64) -> String {
    format!("ticket-v1\n{id}\n{expires}")
}

fn resolve_canonical(
    id: &str,
    expires: u64,
    ticket: &str,
    force_refresh: bool,
    timestamp: u64,
    nonce: &str,
) -> String {
    format!(
        "resolve-v1\n{id}\n{expires}\n{ticket}\n{}\n{timestamp}\n{nonce}",
        u8::from(force_refresh)
    )
}

fn header_text<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    headers.get(name)?.to_str().ok()
}

fn optional_env(name: &str) -> Option<String> {
    env::var(name)
        .ok()
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
}

fn unix_timestamp() -> Result<u64> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .context("系统时间早于 Unix 纪元")
        .map(|duration| duration.as_secs())
}

#[cfg(test)]
pub(crate) mod tests {
    use axum::http::HeaderValue;

    use super::*;

    const SECRET: &str = "0123456789abcdef0123456789abcdef";

    pub(crate) fn relay() -> EdgeRelay {
        EdgeRelay::new(
            "https://edge.example.test/media".to_owned(),
            SECRET.to_owned(),
            Duration::from_secs(3600),
        )
        .unwrap()
    }

    #[test]
    fn 播放地址对文件与有效期签名并正确编码路径() {
        let relay = relay();
        let url = relay
            .playback_url_at("中文/文件 id", 2_000_000_000)
            .unwrap();

        assert_eq!(url.host_str(), Some("edge.example.test"));
        assert!(url.path().starts_with("/media/v/"));
        assert!(
            url.as_str()
                .contains("%E4%B8%AD%E6%96%87%2F%E6%96%87%E4%BB%B6%20id")
        );
        assert_eq!(
            url.query_pairs()
                .find(|(name, _)| name == "expires")
                .unwrap()
                .1,
            "2000000000"
        );
    }

    #[test]
    fn 内部解析必须同时通过票据与_worker_短时签名() {
        let relay = relay();
        let id = "video-id";
        let expires = unix_timestamp().unwrap() + 600;
        let ticket = relay.ticket_signature(id, expires);
        let timestamp = unix_timestamp().unwrap();
        let nonce = "test-nonce-1234";
        let canonical = resolve_canonical(id, expires, &ticket, false, timestamp, nonce);
        let signature = relay.sign(canonical.as_bytes());
        let mut headers = HeaderMap::new();
        headers.insert(TIMESTAMP_HEADER, HeaderValue::from(timestamp));
        headers.insert(NONCE_HEADER, HeaderValue::from_static(nonce));
        headers.insert(SIGNATURE_HEADER, HeaderValue::from_str(&signature).unwrap());

        assert!(relay.verify_resolve_request(id, expires, &ticket, false, &headers));
        assert!(!relay.verify_resolve_request("other", expires, &ticket, false, &headers));
        assert!(!relay.verify_resolve_request(id, expires, &ticket, true, &headers));
    }
}
