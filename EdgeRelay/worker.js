const QUARK_REFERER = "https://pan.quark.cn/";
const QUARK_USER_AGENT =
  "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
  "(KHTML, like Gecko) quark-cloud-drive/3.14.2 Chrome/112.0.5615.165 " +
  "Electron/24.1.3.8 Safari/537.36 Channel/pckk_other_ch";
const DEFAULT_CHUNK_BYTES = 8 * 1024 * 1024;
const DEFAULT_INITIAL_CHUNK_BYTES = 2 * 1024 * 1024;
const MIN_CHUNK_BYTES = 64 * 1024;
const MAX_CHUNK_BYTES = 16 * 1024 * 1024;
const MAX_UPSTREAM_ATTEMPTS = 3;
const DEFAULT_UPSTREAM_HEADER_TIMEOUT_MS = 20_000;
const DEFAULT_UPSTREAM_IDLE_TIMEOUT_MS = 20_000;
const DEFAULT_LEASE_TIMEOUT_MS = 12_000;
const LEASE_CACHE_MAX_ENTRIES = 256;
const LEASE_CACHE_MAX_TTL_MS = 60_000;
// Service 内部签名与票据容忍 60 秒时钟偏差，此处额外留 5 秒安全余量。
const LEASE_CACHE_CLOCK_SKEW_MARGIN_MS = 65_000;

const leaseCache = new Map();
const inFlightForceRefreshes = new Map();
const leaseInvalidatedVersions = new Map();
const leaseForceVersions = new Map();
let leaseCacheVersion = 0;

let activeTimeouts = {
  headerTimeoutMs: DEFAULT_UPSTREAM_HEADER_TIMEOUT_MS,
  idleTimeoutMs: DEFAULT_UPSTREAM_IDLE_TIMEOUT_MS,
  leaseTimeoutMs: DEFAULT_LEASE_TIMEOUT_MS,
};

export default {
  async fetch(request, env, ctx) {
    try {
      return await handleRequest(request, env, ctx);
    } catch (error) {
      if (request.signal?.aborted) throw error;
      console.error(
        "edge_request_failed",
        error instanceof Error ? error.message : "unknown_error",
      );
      return plainError(502, "边缘播放暂时不可用");
    }
  },
};

async function handleRequest(request, env, ctx) {
  const requestUrl = new URL(request.url);
  const match = requestUrl.pathname.match(/^\/v\/([^/]+)$/);
  if (!match) {
    return plainError(404, "没有找到这个播放地址");
  }
  if (request.method === "OPTIONS") {
    return corsPreflight(request, env);
  }
  if (request.method !== "GET" && request.method !== "HEAD") {
    return plainError(405, "不支持这个请求方式");
  }

  const id = decodeURIComponent(match[1]);
  const expires = requestUrl.searchParams.get("expires") ?? "";
  const ticket = requestUrl.searchParams.get("ticket") ?? "";
  if (!/^\d{1,20}$/.test(expires) || !/^[A-Za-z0-9_-]{32,128}$/.test(ticket)) {
    return plainError(403, "播放地址无效或已过期");
  }

  const chunkBytes = resolveChunkBytes(env.EDGE_CHUNK_BYTES);
  const initialChunkBytes = resolveInitialChunkBytes(env.EDGE_INITIAL_CHUNK_BYTES, chunkBytes);
  const range = request.headers.get("range");
  const result = await fetchValidatedRange(
    request,
    env,
    ctx,
    id,
    expires,
    ticket,
    (size) => constrainRange(range, chunkBytes, size, initialChunkBytes),
  );
  const { lease, rangePlan } = result;
  if (rangePlan.unsatisfiable) {
    return rangeNotSatisfiable(request, env, lease.playableSizeBytes);
  }

  const headers = new Headers();
  headers.set("content-type", result.contentType);
  headers.set("content-length", rangePlan.expectedLength.toString());
  headers.set(
    "content-range",
    `bytes ${rangePlan.start}-${rangePlan.end}/${lease.playableSizeBytes}`,
  );
  headers.set("accept-ranges", "bytes");
  headers.set("cache-control", "private, no-store");
  headers.set("cross-origin-resource-policy", "cross-origin");
  headers.set("x-bobo-edge-chunked", "1");
  headers.set("x-bobo-edge-chunk-bytes", rangePlan.chunkBytes.toString());
  headers.set("x-bobo-edge-attempts", result.attempts.toString());
  headers.set("x-bobo-edge-retries", Math.max(0, result.attempts - 1).toString());
  applyCors(headers, request, env);

  return new Response(request.method === "HEAD" ? null : result.body, {
    status: 206,
    headers,
  });
}

async function fetchValidatedRange(
  request,
  env,
  ctx,
  id,
  expires,
  ticket,
  planForSize,
) {
  const clientSignal = request.signal;
  const cacheKey = buildLeaseCacheKey(id, expires, ticket);
  let lease = await resolveLease(env, id, expires, ticket, false, clientSignal);
  let rangePlan = planForSize(lease.playableSizeBytes);
  if (rangePlan.unsatisfiable) return { lease, rangePlan };
  let authRefreshed = false;
  let lastError = new Error("上游视频暂时不可用");

  for (let attempt = 1; attempt <= MAX_UPSTREAM_ATTEMPTS; attempt += 1) {
    if (clientSignal?.aborted) throw clientSignal.reason;
    const attemptController = new AbortController();
    const abortOnClientCancel = () => attemptController.abort(clientSignal?.reason);
    const headerTimer = setTimeout(
      () => attemptController.abort(new DOMException("上游响应头超时", "TimeoutError")),
      activeTimeouts.headerTimeoutMs,
    );
    clientSignal?.addEventListener("abort", abortOnClientCancel, { once: true });

    let refreshLease = false;
    try {
      const upstream = await fetchQuark(
        request,
        lease,
        rangePlan.header,
        attemptController.signal,
      );
      if ([401, 403, 412].includes(upstream.status)) {
        upstream.body?.cancel().catch(() => {});
        invalidateCachedLease(cacheKey, lease);
        refreshLease = !authRefreshed && attempt < MAX_UPSTREAM_ATTEMPTS;
        lastError = new Error("上游租约已过期");
      } else if (isTransientStatus(upstream.status)) {
        upstream.body?.cancel().catch(() => {});
        lastError = new Error(`上游暂时不可用：${upstream.status}`);
      } else if (
        upstream.status !== 206 ||
        !matchesContentRange(
          upstream.headers.get("content-range"),
          rangePlan.start,
          rangePlan.end,
        ) ||
        (upstream.headers.has("content-length") &&
          Number(upstream.headers.get("content-length")) !== rangePlan.expectedLength)
      ) {
        upstream.body?.cancel().catch(() => {});
        lastError = new Error("上游分片响应不完整");
      } else if (request.method === "HEAD") {
        upstream.body?.cancel().catch(() => {});
        return {
          lease,
          rangePlan,
          body: null,
          attempts: attempt,
          contentType: upstream.headers.get("content-type") || "video/mp4",
        };
      } else if (upstream.body == null) {
        lastError = new Error("上游分片缺少正文");
      } else {
        if (clientSignal?.aborted) {
          upstream.body.cancel(clientSignal.reason).catch(() => {});
          throw clientSignal.reason;
        }
        const { readable, done } = createBoundedRangeStream(
          upstream.body,
          rangePlan.expectedLength,
          attemptController,
          clientSignal,
        );
        ctx?.waitUntil?.(done);
        return {
          lease,
          rangePlan,
          body: readable,
          attempts: attempt,
          contentType: upstream.headers.get("content-type") || "video/mp4",
        };
      }
    } catch (error) {
      if (clientSignal?.aborted) throw error;
      lastError = error instanceof Error ? error : new Error("上游网络请求失败");
    } finally {
      clearTimeout(headerTimer);
      clientSignal?.removeEventListener("abort", abortOnClientCancel);
    }

    // 刷新失败直接交给外层处理，不能再用已失效的租约请求分片。
    if (refreshLease) {
      authRefreshed = true;
      const currentPlayableSize = lease.playableSizeBytes;
      lease = await resolveLease(env, id, expires, ticket, true, clientSignal);
      if (lease.playableSizeBytes !== currentPlayableSize) {
        rangePlan = planForSize(lease.playableSizeBytes);
        if (rangePlan.unsatisfiable) return { lease, rangePlan };
      }
    }
    if (attempt < MAX_UPSTREAM_ATTEMPTS) {
      await delay(attempt === 1 ? 150 : 400, clientSignal);
    }
  }
  throw lastError;
}

function createBoundedRangeStream(
  upstreamBody,
  expectedLength,
  upstreamAbortController,
  clientSignal,
) {
  // Cloudflare Workers 运行时会忽略普通 ReadableStream 手动设置的 Content-Length，
  // 必须使用 FixedLengthStream 维持精确定长 206；Node.js 单测环境回退 TransformStream。
  const stream =
    typeof FixedLengthStream === "function"
      ? new FixedLengthStream(expectedLength)
      : new TransformStream();
  const reader = upstreamBody.getReader();
  const writer = stream.writable.getWriter();

  let finished = false;
  let downstreamCancelled = false;
  let idleTimer = null;

  const clearIdleTimer = () => {
    if (idleTimer !== null) {
      clearTimeout(idleTimer);
      idleTimer = null;
    }
  };

  const cancelUpstream = (reason) => {
    clearIdleTimer();
    try {
      if (!upstreamAbortController.signal.aborted) {
        upstreamAbortController.abort(reason);
      }
    } catch {}
    reader.cancel(reason).catch(() => {});
  };

  const onClientAbort = () => {
    const reason = clientSignal?.reason ?? new DOMException("客户端已取消", "AbortError");
    cancelUpstream(reason);
    writer.abort(reason).catch(() => {});
  };

  clientSignal?.addEventListener("abort", onClientAbort, { once: true });

  writer.closed.catch((reason) => {
    if (!finished) {
      downstreamCancelled = true;
      cancelUpstream(reason);
    }
  });

  const done = (async () => {
    let forwarded = 0;
    try {
      if (clientSignal?.aborted) {
        throw clientSignal.reason ?? new DOMException("客户端已取消", "AbortError");
      }
      while (true) {
        const readResult = await readWithIdleTimeout(
          reader,
          activeTimeouts.idleTimeoutMs,
          (timer) => {
            idleTimer = timer;
          },
          clearIdleTimer,
          (timeoutError) => cancelUpstream(timeoutError),
        );
        if (downstreamCancelled) {
          return;
        }
        if (clientSignal?.aborted) {
          throw clientSignal.reason ?? new DOMException("客户端已取消", "AbortError");
        }
        if (readResult.done) {
          break;
        }
        const chunk = readResult.value;
        if (!chunk || chunk.byteLength === 0) {
          continue;
        }
        if (chunk.byteLength > expectedLength - forwarded) {
          const overflowError = new Error("上游分片超过预期长度");
          cancelUpstream(overflowError);
          throw overflowError;
        }
        await writer.write(chunk);
        forwarded += chunk.byteLength;
      }
      if (forwarded !== expectedLength) {
        throw new Error("上游分片提前结束");
      }
      await writer.close();
    } catch (error) {
      cancelUpstream(error);
      if (!downstreamCancelled) {
        await writer.abort(error).catch(() => {});
      }
    } finally {
      finished = true;
      clearIdleTimer();
      clientSignal?.removeEventListener("abort", onClientAbort);
      try {
        reader.releaseLock();
      } catch {}
      try {
        writer.releaseLock();
      } catch {}
    }
  })();

  return { readable: stream.readable, done };
}

function readWithIdleTimeout(reader, timeoutMs, setTimer, clearTimer, onTimeout) {
  return new Promise((resolve, reject) => {
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      const error = new DOMException("上游分片读取空闲超时", "TimeoutError");
      onTimeout(error);
      reject(error);
    }, timeoutMs);
    setTimer(timer);
    reader.read().then(
      (result) => {
        if (settled) return;
        settled = true;
        clearTimer();
        resolve(result);
      },
      (error) => {
        if (settled) return;
        settled = true;
        clearTimer();
        reject(error);
      },
    );
  });
}

function buildLeaseCacheKey(id, expires, ticket) {
  return `${id}\n${expires}\n${ticket}`;
}

function computeLeaseCacheExpiryMs(expiresStr, nowMs) {
  const ticketExpiresMs = Number(expiresStr) * 1000;
  if (!Number.isFinite(ticketExpiresMs)) return 0;
  const safeTicketDeadline = ticketExpiresMs - LEASE_CACHE_CLOCK_SKEW_MARGIN_MS;
  const expiresAtMs = Math.min(nowMs + LEASE_CACHE_MAX_TTL_MS, safeTicketDeadline);
  return expiresAtMs > nowMs ? expiresAtMs : 0;
}

function getCachedLease(cacheKey, nowMs) {
  const entry = leaseCache.get(cacheKey);
  if (!entry) return null;
  if (entry.expiresAtMs <= nowMs) {
    leaseCache.delete(cacheKey);
    return null;
  }
  leaseCache.delete(cacheKey);
  leaseCache.set(cacheKey, entry);
  return entry.lease;
}

function setBoundedMapEntry(map, key, value) {
  map.delete(key);
  while (map.size >= LEASE_CACHE_MAX_ENTRIES) {
    const oldestKey = map.keys().next().value;
    if (oldestKey === undefined) break;
    map.delete(oldestKey);
  }
  map.set(key, value);
}

function setCachedLease(
  cacheKey,
  lease,
  expiresStr,
  { force, requestSeq, startVersion, sawForceInFlight },
  nowMs,
) {
  const existing = leaseCache.get(cacheKey);
  if (force) {
    // 并发强刷乱序返回时，禁止较早发起的旧强刷覆盖已提交的新强刷结果。
    const latestForceSeq = leaseForceVersions.get(cacheKey) ?? 0;
    if (latestForceSeq > requestSeq) {
      return;
    }
  } else {
    // 强刷窗口内发起或返回的普通请求可能来自回源旧缓存，绝不允许覆盖强刷结果。
    if (sawForceInFlight || (inFlightForceRefreshes.get(cacheKey) ?? 0) > 0) {
      return;
    }
    const lastInvalidated = leaseInvalidatedVersions.get(cacheKey) ?? 0;
    if (lastInvalidated > startVersion) {
      return;
    }
    if (existing && existing.version > startVersion) {
      return;
    }
  }
  const expiresAtMs = computeLeaseCacheExpiryMs(expiresStr, nowMs);
  if (expiresAtMs <= nowMs) {
    if (force) {
      setBoundedMapEntry(leaseForceVersions, cacheKey, requestSeq);
      if (existing) {
        leaseCache.delete(cacheKey);
      }
    }
    return;
  }
  const commitVersion = ++leaseCacheVersion;
  if (force) {
    setBoundedMapEntry(leaseForceVersions, cacheKey, requestSeq);
  }
  setBoundedMapEntry(leaseCache, cacheKey, {
    lease,
    expiresAtMs,
    version: commitVersion,
  });
}

function invalidateCachedLease(cacheKey, failedLease) {
  const existing = leaseCache.get(cacheKey);
  if (existing && existing.lease !== failedLease) {
    // 缓存已更新为另一份新租约，禁止用旧租约的 403/412 误删或干扰新租约。
    return;
  }
  if (existing) {
    leaseCache.delete(cacheKey);
  }
  // 无论命中待删旧条目，还是该条目刚自然过期为空，都推进失效版本，
  // 阻断在此之前发起的在途普通请求晚到后复活已失效的旧直链（不影响 force 强刷写回）。
  setBoundedMapEntry(leaseInvalidatedVersions, cacheKey, ++leaseCacheVersion);
}

async function resolveLease(env, id, expires, ticket, force, clientSignal) {
  if (clientSignal?.aborted) throw clientSignal.reason;
  requireEnvironment(env);
  const cacheKey = buildLeaseCacheKey(id, expires, ticket);
  if (!force) {
    const cached = getCachedLease(cacheKey, Date.now());
    if (cached != null) return cached;
  }
  const startVersion = leaseCacheVersion;
  const requestSeq = force ? ++leaseCacheVersion : startVersion;
  const sawForceInFlight = !force && (inFlightForceRefreshes.get(cacheKey) ?? 0) > 0;
  if (force) {
    inFlightForceRefreshes.set(cacheKey, (inFlightForceRefreshes.get(cacheKey) ?? 0) + 1);
  }

  const base = ensureTrailingSlash(env.ORIGIN_API_BASE);
  const url = new URL(`internal/edge/quark/${encodeURIComponent(id)}`, base);
  url.searchParams.set("expires", expires);
  url.searchParams.set("ticket", ticket);
  if (force) url.searchParams.set("force", "true");

  const timestamp = Math.floor(Date.now() / 1000).toString();
  const nonce = crypto.randomUUID().replaceAll("-", "");
  const canonical = [
    "resolve-v1",
    id,
    expires,
    ticket,
    force ? "1" : "0",
    timestamp,
    nonce,
  ].join("\n");
  let value;
  try {
    const signature = await hmacBase64Url(env.EDGE_SHARED_SECRET, canonical);
    const { signal, cleanup } = timedSignal(clientSignal, activeTimeouts.leaseTimeoutMs);
    try {
      const response = await fetch(url, {
        method: "GET",
        redirect: "manual",
        signal,
        headers: {
          "x-bobo-edge-timestamp": timestamp,
          "x-bobo-edge-nonce": nonce,
          "x-bobo-edge-signature": signature,
        },
      });
      if (!response.ok) {
        response.body?.cancel().catch(() => {});
        throw new Error("边缘租约解析失败");
      }
      value = await response.json();
    } finally {
      cleanup();
    }
    if (
      typeof value?.url !== "string" ||
      typeof value?.puus !== "string" ||
      !value.puus ||
      !Number.isSafeInteger(value?.playableSizeBytes) ||
      value.playableSizeBytes <= 0
    ) {
      throw new Error("边缘租约格式无效");
    }
    validateQuarkUrl(new URL(value.url));
    setCachedLease(
      cacheKey,
      value,
      expires,
      { force, requestSeq, startVersion, sawForceInFlight },
      Date.now(),
    );
    return value;
  } finally {
    if (force) {
      const remaining = (inFlightForceRefreshes.get(cacheKey) ?? 1) - 1;
      if (remaining <= 0) {
        inFlightForceRefreshes.delete(cacheKey);
      } else {
        inFlightForceRefreshes.set(cacheKey, remaining);
      }
    }
  }
}

async function fetchQuark(clientRequest, lease, rangeHeader, signal) {
  let url = new URL(lease.url);
  for (let redirect = 0; redirect <= 4; redirect += 1) {
    if (signal.aborted) throw signal.reason;
    validateQuarkUrl(url);
    const headers = new Headers({
      Cookie: `__puus=${lease.puus}`,
      Referer: QUARK_REFERER,
      "User-Agent": QUARK_USER_AGENT,
    });
    if (rangeHeader) headers.set("range", rangeHeader);
    const response = await fetch(url, {
      method: clientRequest.method,
      headers,
      redirect: "manual",
      signal,
    });
    if (![301, 302, 303, 307, 308].includes(response.status)) {
      return response;
    }
    const location = response.headers.get("location");
    response.body?.cancel().catch(() => {});
    if (!location || redirect === 4) {
      throw new Error("夸克媒体重定向无效");
    }
    url = new URL(location, url);
  }
  throw new Error("夸克媒体重定向过多");
}

function resolveChunkBytes(value) {
  if (value == null || value === "") return DEFAULT_CHUNK_BYTES;
  const parsed = Number(value);
  if (!Number.isSafeInteger(parsed)) return DEFAULT_CHUNK_BYTES;
  return Math.min(Math.max(parsed, MIN_CHUNK_BYTES), MAX_CHUNK_BYTES);
}

function resolveInitialChunkBytes(value, maxChunkBytes) {
  const fallback = Math.min(DEFAULT_INITIAL_CHUNK_BYTES, maxChunkBytes);
  if (value == null || value === "") return fallback;
  const parsed = Number(value);
  if (!Number.isSafeInteger(parsed)) return fallback;
  return Math.min(Math.max(parsed, MIN_CHUNK_BYTES), maxChunkBytes);
}

function constrainRange(value, chunkBytes, playableSizeBytes, initialChunkBytes = chunkBytes) {
  if (!Number.isSafeInteger(playableSizeBytes) || playableSizeBytes <= 0) {
    throw new Error("有效视频长度无效");
  }
  if (!value) {
    return buildRangePlan(0, playableSizeBytes - 1, null, initialChunkBytes, playableSizeBytes);
  }
  const normalized = value.trim();
  const suffix = normalized.match(/^bytes=-(\d+)$/i);
  if (suffix) {
    const requestedLength = Number(suffix[1]);
    if (!Number.isSafeInteger(requestedLength) || requestedLength <= 0) {
      return unsatisfiableRange(chunkBytes);
    }
    const length = Math.min(requestedLength, playableSizeBytes, chunkBytes);
    return buildRangePlan(
      playableSizeBytes - length,
      playableSizeBytes - 1,
      normalized,
      chunkBytes,
      playableSizeBytes,
    );
  }
  const match = normalized.match(/^bytes=(\d+)-(\d*)$/i);
  if (!match) return unsatisfiableRange(chunkBytes);
  const start = Number(match[1]);
  const requestedEnd = match[2] === "" ? null : Number(match[2]);
  if (
    !Number.isSafeInteger(start) ||
    start < 0 ||
    (requestedEnd != null &&
      (!Number.isSafeInteger(requestedEnd) || requestedEnd < start))
  ) {
    return unsatisfiableRange(chunkBytes);
  }
  if (start >= playableSizeBytes) return unsatisfiableRange(chunkBytes);
  return buildRangePlan(
    start,
    requestedEnd ?? playableSizeBytes - 1,
    normalized,
    start === 0 && requestedEnd == null ? initialChunkBytes : chunkBytes,
    playableSizeBytes,
  );
}

function buildRangePlan(start, requestedEnd, original, chunkBytes, playableSizeBytes) {
  const end = Math.min(requestedEnd, start + chunkBytes - 1, playableSizeBytes - 1);
  const header = `bytes=${start}-${end}`;
  return {
    header,
    constrained: original == null || header.toLowerCase() !== original.toLowerCase(),
    chunkBytes,
    start,
    end,
    expectedLength: end - start + 1,
    unsatisfiable: false,
  };
}

function unsatisfiableRange(chunkBytes) {
  return {
    header: null,
    constrained: false,
    chunkBytes,
    start: null,
    end: null,
    expectedLength: 0,
    unsatisfiable: true,
  };
}

function matchesContentRange(value, start, end) {
  if (typeof value !== "string") return false;
  const match = value.trim().match(/^bytes (\d+)-(\d+)\/(\d+|\*)$/i);
  if (match == null || Number(match[1]) !== start || Number(match[2]) !== end) {
    return false;
  }
  return match[3] === "*" || Number(match[3]) > end;
}

function isTransientStatus(status) {
  return status === 408 || status === 429 || (status >= 500 && status <= 599);
}

function timedSignal(clientSignal, milliseconds) {
  if (clientSignal?.aborted) throw clientSignal.reason;
  const controller = new AbortController();
  const abort = () => controller.abort(clientSignal?.reason);
  const timer = setTimeout(abort, milliseconds);
  clientSignal?.addEventListener("abort", abort, { once: true });
  return {
    signal: controller.signal,
    cleanup() {
      clearTimeout(timer);
      clientSignal?.removeEventListener("abort", abort);
    },
  };
}

function delay(milliseconds, clientSignal) {
  return new Promise((resolve, reject) => {
    if (clientSignal?.aborted) return reject(clientSignal.reason);
    const timer = setTimeout(() => {
      clientSignal?.removeEventListener("abort", abort);
      resolve();
    }, milliseconds);
    const abort = () => {
      clearTimeout(timer);
      reject(clientSignal.reason);
    };
    clientSignal?.addEventListener("abort", abort, { once: true });
  });
}

async function hmacBase64Url(secret, message) {
  const encoder = new TextEncoder();
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const bytes = new Uint8Array(
    await crypto.subtle.sign("HMAC", key, encoder.encode(message)),
  );
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
}

function validateQuarkUrl(url) {
  const host = url.hostname.toLowerCase();
  if (url.protocol !== "https:" || (host !== "quark.cn" && !host.endsWith(".quark.cn"))) {
    throw new Error("拒绝访问非夸克地址");
  }
}

function requireEnvironment(env) {
  if (
    typeof env.ORIGIN_API_BASE !== "string" ||
    !env.ORIGIN_API_BASE.startsWith("https://") ||
    typeof env.EDGE_SHARED_SECRET !== "string" ||
    env.EDGE_SHARED_SECRET.length < 32
  ) {
    throw new Error("边缘环境变量未配置");
  }
}

function ensureTrailingSlash(value) {
  return value.endsWith("/") ? value : `${value}/`;
}

function corsPreflight(request, env) {
  const headers = new Headers({
    "access-control-allow-methods": "GET, HEAD, OPTIONS",
    "access-control-allow-headers": "Range, If-Range, If-None-Match, If-Modified-Since",
    "access-control-max-age": "86400",
  });
  applyCors(headers, request, env);
  return new Response(null, { status: 204, headers });
}

function applyCors(headers, request, env) {
  const origin = request.headers.get("origin");
  if (origin && origin === env.ALLOWED_ORIGIN) {
    headers.set("access-control-allow-origin", origin);
    headers.set(
      "access-control-expose-headers",
      "Accept-Ranges, Content-Length, Content-Range, Content-Type, X-BoBo-Edge-Chunked, X-BoBo-Edge-Chunk-Bytes, X-BoBo-Edge-Attempts, X-BoBo-Edge-Retries",
    );
    headers.append("vary", "Origin");
  }
}

function clearLeaseCacheForTests() {
  leaseCache.clear();
  inFlightForceRefreshes.clear();
  leaseInvalidatedVersions.clear();
  leaseForceVersions.clear();
  leaseCacheVersion = 0;
}

function getLeaseCacheSizeForTests() {
  return leaseCache.size;
}

function setTimeoutsForTests(overrides = {}) {
  activeTimeouts = {
    headerTimeoutMs: overrides.headerTimeoutMs ?? DEFAULT_UPSTREAM_HEADER_TIMEOUT_MS,
    idleTimeoutMs: overrides.idleTimeoutMs ?? DEFAULT_UPSTREAM_IDLE_TIMEOUT_MS,
    leaseTimeoutMs: overrides.leaseTimeoutMs ?? DEFAULT_LEASE_TIMEOUT_MS,
  };
}

function resetTimeoutsForTests() {
  setTimeoutsForTests();
}

export {
  DEFAULT_LEASE_TIMEOUT_MS,
  LEASE_CACHE_MAX_ENTRIES,
  clearLeaseCacheForTests,
  constrainRange,
  getLeaseCacheSizeForTests,
  matchesContentRange,
  resetTimeoutsForTests,
  resolveChunkBytes,
  resolveInitialChunkBytes,
  setTimeoutsForTests,
};

function rangeNotSatisfiable(request, env, playableSizeBytes) {
  const headers = new Headers({
    "accept-ranges": "bytes",
    "content-range": `bytes */${playableSizeBytes}`,
    "cache-control": "private, no-store",
  });
  applyCors(headers, request, env);
  return new Response(null, { status: 416, headers });
}

function plainError(status, message) {
  return new Response(message, {
    status,
    headers: {
      "content-type": "text/plain; charset=utf-8",
      "cache-control": "no-store",
    },
  });
}
