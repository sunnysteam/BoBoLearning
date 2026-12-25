import assert from "node:assert/strict";
import { webcrypto } from "node:crypto";
import test, { beforeEach } from "node:test";

import worker, {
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
} from "./worker.js";

if (!globalThis.crypto) {
  Object.defineProperty(globalThis, "crypto", { value: webcrypto });
}

beforeEach(() => {
  clearLeaseCacheForTests();
  resetTimeoutsForTests();
});

const chunkBytes = 8 * 1024 * 1024;
const initialChunkBytes = 2 * 1024 * 1024;
const playableSizeBytes = 20 * 1024 * 1024 + 123;

const env = {
  ORIGIN_API_BASE: "https://origin.example.com/api/v1/",
  EDGE_SHARED_SECRET: "s".repeat(32),
  ALLOWED_ORIGIN: "https://app.example.com",
};

function mediaRequest(range, { signal, id = "video", expires = "9999999999", ticket = "a".repeat(32), origin } = {}) {
  const headers = {};
  if (range) headers.range = range;
  if (origin) headers.origin = origin;
  return new Request(
    `https://edge.example.com/v/${encodeURIComponent(id)}?expires=${expires}&ticket=${ticket}`,
    { headers, signal },
  );
}

function mockRelay(t, media, refreshResult = playableSizeBytes) {
  const leases = [];
  const ranges = [];
  let leaseSeq = 0;
  t.mock.method(globalThis, "fetch", async (url, init) => {
    const parsed = new URL(url instanceof Request ? url.url : url.toString());
    if (parsed.hostname === "origin.example.com") {
      const force = parsed.searchParams.get("force") === "true";
      leases.push({ force, path: parsed.pathname, ticket: parsed.searchParams.get("ticket") });
      if (force && refreshResult instanceof Response) return refreshResult;
      leaseSeq += 1;
      return Response.json({
        url: `https://video.quark.cn/test-${leaseSeq}.mp4`,
        puus: `temporary-${leaseSeq}`,
        playableSizeBytes: force ? refreshResult : playableSizeBytes,
      });
    }
    const range = new Headers(init.headers).get("range");
    ranges.push(range);
    return media(range, ranges.length, init.signal, parsed.toString());
  });
  return { leases, ranges };
}

function partial(range, body, total = playableSizeBytes) {
  return new Response(body, {
    status: 206,
    headers: {
      "content-type": "video/mp4",
      "content-range": `${range.replace("=", " ")}/${total}`,
    },
  });
}

test("开放式 Range 会收窄为固定 8 MiB", () => {
  assert.deepEqual(constrainRange("bytes=0-", chunkBytes, playableSizeBytes), {
    header: "bytes=0-8388607",
    constrained: true,
    chunkBytes,
    start: 0,
    end: 8388607,
    expectedLength: chunkBytes,
    unsatisfiable: false,
  });
  assert.equal(
    constrainRange("bytes=393216-", chunkBytes, playableSizeBytes).header,
    "bytes=393216-8781823",
  );
});

test("大范围会收窄，小范围保持原样", () => {
  assert.equal(
    constrainRange("bytes=10-19999999", chunkBytes, playableSizeBytes).header,
    "bytes=10-8388617",
  );
  assert.deepEqual(constrainRange("bytes=10-99", chunkBytes, playableSizeBytes), {
    header: "bytes=10-99",
    constrained: false,
    chunkBytes,
    start: 10,
    end: 99,
    expectedLength: 90,
    unsatisfiable: false,
  });
});

test("后缀 Range 按有效长度解析，多段和非法 Range 返回不可满足", () => {
  const suffix = constrainRange("bytes=-1024", chunkBytes, playableSizeBytes);
  assert.equal(suffix.header, `bytes=${playableSizeBytes - 1024}-${playableSizeBytes - 1}`);
  assert.equal(suffix.expectedLength, 1024);
  for (const value of ["bytes=0-1,4-5", "broken"]) {
    assert.equal(constrainRange(value, chunkBytes, playableSizeBytes).unsatisfiable, true);
  }
});

test("尾部分片裁到有效长度，越界请求返回 416 计划", () => {
  const tail = constrainRange(
    `bytes=${playableSizeBytes - 1000}-`,
    chunkBytes,
    playableSizeBytes,
  );
  assert.equal(tail.end, playableSizeBytes - 1);
  assert.equal(tail.expectedLength, 1000);
  assert.equal(
    constrainRange(`bytes=${playableSizeBytes}-`, chunkBytes, playableSizeBytes).unsatisfiable,
    true,
  );
});

test("无 Range 请求也只领取第一个完整分片", () => {
  const plan = constrainRange(null, chunkBytes, playableSizeBytes);
  assert.equal(plan.header, "bytes=0-8388607");
  assert.equal(plan.expectedLength, chunkBytes);
  assert.equal(plan.constrained, true);
});

test("只接受与请求起止一致的 Content-Range", () => {
  assert.equal(matchesContentRange("bytes 10-99/1000", 10, 99), true);
  assert.equal(matchesContentRange("bytes 10-99/*", 10, 99), true);
  assert.equal(matchesContentRange("bytes 10-99/50", 10, 99), false);
  assert.equal(matchesContentRange("bytes 10-98/1000", 10, 99), false);
  assert.equal(matchesContentRange(null, 10, 99), false);
});

test("分片大小采用安全默认值并限制上下界", () => {
  assert.equal(resolveChunkBytes(undefined), chunkBytes);
  assert.equal(resolveChunkBytes("bad"), chunkBytes);
  assert.equal(resolveChunkBytes("1"), 64 * 1024);
  assert.equal(resolveChunkBytes(String(32 * 1024 * 1024)), 16 * 1024 * 1024);
});

test("首片配置受常规分片上限约束，显式结束位置仍使用常规上限", () => {
  assert.equal(resolveInitialChunkBytes(undefined, 131072), 131072);
  assert.equal(resolveInitialChunkBytes("bad", chunkBytes), initialChunkBytes);
  assert.equal(resolveInitialChunkBytes("1", chunkBytes), 65536);
  assert.equal(resolveInitialChunkBytes("9999999", chunkBytes), chunkBytes);
  assert.equal(constrainRange("bytes=0-3000000", chunkBytes, playableSizeBytes, 65536).end, 3000000);
});

test("Worker 在提交响应前重试临时失败并改写为有效总长度", async (t) => {
  let upstreamAttempts = 0;
  const upstreamRanges = [];
  t.mock.method(globalThis, "fetch", async (input, init = {}) => {
    const url = new URL(input instanceof Request ? input.url : input.toString());
    if (url.hostname === "origin.example.com") {
      return Response.json({
        url: "https://video.quark.cn/test.mp4",
        puus: "temporary",
        playableSizeBytes: 8,
      });
    }
    upstreamAttempts += 1;
    upstreamRanges.push(new Headers(init.headers).get("range"));
    if (upstreamAttempts === 1) {
      return new Response(null, { status: 503 });
    }
    return new Response(new Uint8Array([2, 3, 4, 5]), {
      status: 206,
      headers: {
        "content-type": "video/mp4",
        "content-length": "4",
        "content-range": "bytes 2-5/10",
      },
    });
  });

  const response = await worker.fetch(
    mediaRequest("bytes=2-5", { origin: "https://app.example.com" }),
    env,
  );

  assert.equal(response.status, 206);
  assert.equal(response.headers.get("content-range"), "bytes 2-5/8");
  assert.equal(response.headers.get("x-bobo-edge-attempts"), "2");
  assert.deepEqual(upstreamRanges, ["bytes=2-5", "bytes=2-5"]);
  assert.deepEqual([...new Uint8Array(await response.arrayBuffer())], [2, 3, 4, 5]);
});

test("Worker 无 Range 和开放式首片默认 2 MiB，后续 8 MiB，并支持首片配置", async (t) => {
  const { ranges, leases } = mockRelay(t, (range) => {
    const [start, end] = range.slice(6).split("-").map(Number);
    return partial(range, new Uint8Array(end - start + 1));
  });
  for (const [range, expected, config] of [
    [null, initialChunkBytes, env],
    ["bytes=0-", initialChunkBytes, env],
    [`bytes=${initialChunkBytes}-`, chunkBytes, env],
    ["bytes=0-", 131072, { ...env, EDGE_INITIAL_CHUNK_BYTES: "131072" }],
  ]) {
    const response = await worker.fetch(mediaRequest(range), config);
    assert.equal(response.status, 206);
    assert.equal(response.headers.get("x-bobo-edge-chunk-bytes"), String(expected));
    assert.equal(response.headers.get("content-length"), String(expected));
    assert.equal((await response.arrayBuffer()).byteLength, expected);
  }
  assert.deepEqual(ranges, [
    "bytes=0-2097151",
    "bytes=0-2097151",
    "bytes=2097152-10485759",
    "bytes=0-131071",
  ]);
  // 同票据连续分片应命中 Worker 内存短期租约缓存，仅回源一次。
  assert.equal(leases.length, 1);
});

test("流式透传在上游结束前即返回首字节", { timeout: 3000 }, async (t) => {
  let upstreamController;
  mockRelay(t, (range) =>
    partial(range, new ReadableStream({
      start(controller) {
        upstreamController = controller;
        controller.enqueue(Uint8Array.of(10, 20));
      },
    })),
  );

  const response = await worker.fetch(mediaRequest("bytes=0-3"), env);
  assert.equal(response.status, 206);
  assert.equal(response.headers.get("content-length"), "4");

  const reader = response.body.getReader();
  const first = await reader.read();
  assert.equal(first.done, false);
  assert.deepEqual([...first.value], [10, 20]);

  upstreamController.enqueue(Uint8Array.of(30, 40));
  upstreamController.close();

  const second = await reader.read();
  assert.equal(second.done, false);
  assert.deepEqual([...second.value], [30, 40]);

  const end = await reader.read();
  assert.equal(end.done, true);
});

test("流式透传超长时不泄漏任何超出字节并立即取消上游", { timeout: 3000 }, async (t) => {
  let upstreamCancelled = false;
  mockRelay(t, (range) =>
    partial(range, new ReadableStream({
      start(controller) {
        controller.enqueue(Uint8Array.of(2, 3));
        controller.enqueue(Uint8Array.of(4, 5, 6));
      },
      cancel() {
        upstreamCancelled = true;
      },
    })),
  );

  const response = await worker.fetch(mediaRequest("bytes=2-5"), env);
  assert.equal(response.status, 206);

  const reader = response.body.getReader();
  const received = [];
  await assert.rejects(async () => {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      received.push(...value);
    }
  });
  assert.deepEqual(received, [2, 3]);
  assert.equal(upstreamCancelled, true);
});

test("流式透传短读时终止正文流，不冒充完整分片", { timeout: 3000 }, async (t) => {
  mockRelay(t, (range) => partial(range, Uint8Array.of(2, 3)));

  const response = await worker.fetch(mediaRequest("bytes=2-5"), env);
  assert.equal(response.status, 206);
  await assert.rejects(() => response.arrayBuffer());
});

test("慢速持续传输只要分块间隔低于空闲超时即可完整交付", { timeout: 3000 }, async (t) => {
  setTimeoutsForTests({ idleTimeoutMs: 80 });
  mockRelay(t, (range) =>
    partial(range, new ReadableStream({
      async start(controller) {
        for (const byte of [1, 2, 3, 4]) {
          await new Promise((resolve) => setTimeout(resolve, 35));
          controller.enqueue(Uint8Array.of(byte));
        }
        controller.close();
      },
    })),
  );

  const response = await worker.fetch(mediaRequest("bytes=0-3"), env);
  assert.equal(response.status, 206);
  assert.deepEqual([...new Uint8Array(await response.arrayBuffer())], [1, 2, 3, 4]);
});

test("流式读取连续无字节超过空闲超时会取消上游并报错", { timeout: 3000 }, async (t) => {
  setTimeoutsForTests({ idleTimeoutMs: 60 });
  let upstreamCancelled = false;
  mockRelay(t, (range) =>
    partial(range, new ReadableStream({
      start(controller) {
        controller.enqueue(Uint8Array.of(1));
      },
      cancel() {
        upstreamCancelled = true;
      },
    })),
  );

  const response = await worker.fetch(mediaRequest("bytes=0-3"), env);
  assert.equal(response.status, 206);
  await assert.rejects(() => response.arrayBuffer());
  assert.equal(upstreamCancelled, true);
});

test("刷新租约缩短有效长度后重算上游范围和下游响应头", async (t) => {
  const { ranges, leases } = mockRelay(
    t,
    (range, attempt) => attempt === 1
      ? new Response(null, { status: 403 })
      : partial(range, Uint8Array.of(4, 5)),
    6,
  );
  const response = await worker.fetch(mediaRequest("bytes=4-9"), env);
  assert.equal(response.status, 206);
  assert.deepEqual(leases.map((item) => item.force), [false, true]);
  assert.deepEqual(ranges, ["bytes=4-9", "bytes=4-5"]);
  assert.equal(response.headers.get("content-range"), "bytes 4-5/6");
  assert.equal(response.headers.get("content-length"), "2");
  assert.deepEqual([...new Uint8Array(await response.arrayBuffer())], [4, 5]);
});

test("CDN 返回 403 后强制刷新租约失败立即返回 502，不复用旧租约", async (t) => {
  const { ranges, leases } = mockRelay(
    t,
    () => new Response(null, { status: 403 }),
    new Response(null, { status: 502 }),
  );
  const response = await worker.fetch(mediaRequest("bytes=2-5"), env);
  assert.equal(response.status, 502);
  assert.deepEqual(leases.map((item) => item.force), [false, true]);
  assert.deepEqual(ranges, ["bytes=2-5"]);
});

test("刷新后起点越界立即返回最新长度的 416", async (t) => {
  const { ranges, leases } = mockRelay(t, () => new Response(null, { status: 412 }), 4);
  const response = await worker.fetch(mediaRequest("bytes=4-9"), env);
  assert.equal(response.status, 416);
  assert.equal(response.headers.get("content-range"), "bytes */4");
  assert.deepEqual(leases.map((item) => item.force), [false, true]);
  assert.deepEqual(ranges, ["bytes=4-9"]);
});

test("租约默认超时为 12 秒，超时后取消并返回 502", { timeout: 16000 }, async (t) => {
  assert.equal(DEFAULT_LEASE_TIMEOUT_MS, 12_000);
  let elapsed;
  const fetchMock = t.mock.method(globalThis, "fetch", (_, { signal }) =>
    new Promise((_, reject) => {
      const start = performance.now();
      signal.addEventListener("abort", () => {
        elapsed = performance.now() - start;
        reject(signal.reason);
      });
    }));
  const response = await worker.fetch(mediaRequest("bytes=0-"), env);
  assert.equal(response.status, 502);
  assert.equal(fetchMock.mock.callCount(), 1);
  assert.ok(elapsed >= 11900 && elapsed < 15000, `租约耗时 ${elapsed} ms`);
});

test("客户端在已返回流读取中取消会终止上游流且不再重试", { timeout: 3000 }, async (t) => {
  const client = new AbortController();
  let cancelled = false;
  let upstreamSignal;
  const { ranges, leases } = mockRelay(t, (range, _, signal) => {
    upstreamSignal = signal;
    return partial(range, new ReadableStream({
      start(controller) {
        controller.enqueue(Uint8Array.of(0));
        setTimeout(() => client.abort(new DOMException("客户端断开", "AbortError")), 15);
      },
      cancel() {
        cancelled = true;
      },
    }));
  });

  const response = await worker.fetch(mediaRequest("bytes=0-2", { signal: client.signal }), env);
  assert.equal(response.status, 206);
  await assert.rejects(() => response.arrayBuffer(), { name: "AbortError" });
  assert.equal(upstreamSignal.aborted, true);
  assert.equal(cancelled, true);
  assert.deepEqual(leases.map((item) => item.force), [false]);
  assert.deepEqual(ranges, ["bytes=0-2"]);
});

test("下游主动取消响应流会立即取消上游读取", { timeout: 3000 }, async (t) => {
  let cancelled = false;
  let upstreamSignal;
  mockRelay(t, (range, _, signal) => {
    upstreamSignal = signal;
    return partial(range, new ReadableStream({
      start(controller) {
        controller.enqueue(Uint8Array.of(1));
      },
      cancel() {
        cancelled = true;
      },
    }));
  });

  const response = await worker.fetch(mediaRequest("bytes=0-3"), env);
  const reader = response.body.getReader();
  const first = await reader.read();
  assert.deepEqual([...first.value], [1]);
  await reader.cancel("用户切走视频");
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(upstreamSignal.aborted, true);
  assert.equal(cancelled, true);
});

test("退避期间客户端取消后不再请求上游或刷新租约", async (t) => {
  const client = new AbortController();
  const { ranges, leases } = mockRelay(t, () => {
    setTimeout(() => client.abort(), 10);
    return new Response(null, { status: 503 });
  });
  await assert.rejects(
    worker.fetch(mediaRequest("bytes=0-2", { signal: client.signal }), env),
    { name: "AbortError" },
  );
  assert.deepEqual(leases.map((item) => item.force), [false]);
  assert.deepEqual(ranges, ["bytes=0-2"]);
});

test("第三次尝试才收到 403 时不再领取租约且使失败租约缓存失效", async (t) => {
  const { ranges, leases } = mockRelay(t, (_, attempt) =>
    new Response(null, { status: attempt === 3 ? 403 : 503 }));
  const response = await worker.fetch(mediaRequest("bytes=0-2"), env);
  assert.equal(response.status, 502);
  assert.deepEqual(leases.map((item) => item.force), [false]);
  assert.deepEqual(ranges, Array(3).fill("bytes=0-2"));

  // 下一次请求同一票据时不应复用刚因 403 失效的旧租约。
  await worker.fetch(mediaRequest("bytes=0-2"), env);
  assert.equal(leases.length, 2);
});

test("租约缓存严格按 (id, expires, ticket) 隔离，临近过期不入缓存", async (t) => {
  const { leases } = mockRelay(t, (range) => partial(range, Uint8Array.of(1, 2, 3, 4)));
  const ticketA = "a".repeat(32);
  const ticketB = "b".repeat(32);

  // 同票据二次请求命中缓存。
  await (await worker.fetch(mediaRequest("bytes=0-3", { ticket: ticketA }), env)).arrayBuffer();
  await (await worker.fetch(mediaRequest("bytes=0-3", { ticket: ticketA }), env)).arrayBuffer();
  assert.equal(leases.length, 1);

  // 不同票据绝不共享同一视频缓存。
  await (await worker.fetch(mediaRequest("bytes=0-3", { ticket: ticketB }), env)).arrayBuffer();
  assert.equal(leases.length, 2);

  // 距离过期不足 65 秒（覆盖服务端 60 秒时钟偏差容忍）的票据绝不缓存。
  const soonExpires = String(Math.floor(Date.now() / 1000) + 60);
  await (await worker.fetch(mediaRequest("bytes=0-3", { expires: soonExpires, ticket: ticketA }), env)).arrayBuffer();
  await (await worker.fetch(mediaRequest("bytes=0-3", { expires: soonExpires, ticket: ticketA }), env)).arrayBuffer();
  assert.equal(leases.length, 4);
});

test("租约缓存到达容量上限时按最旧淘汰且不超过 256 条", async (t) => {
  mockRelay(t, (range) => partial(range, Uint8Array.of(1)));
  for (let i = 0; i < LEASE_CACHE_MAX_ENTRIES + 10; i += 1) {
    const response = await worker.fetch(
      mediaRequest("bytes=0-0", { id: `video-${i}` }),
      env,
    );
    await response.arrayBuffer();
  }
  assert.equal(getLeaseCacheSizeForTests(), LEASE_CACHE_MAX_ENTRIES);
});

function deferred() {
  let resolve;
  const promise = new Promise((r) => {
    resolve = r;
  });
  return { promise, resolve };
}

test("强刷窗口内发起的普通请求晚到不得覆盖已强刷的新租约", async (t) => {
  let failStale = false;
  const forceStarted = deferred();
  const releaseForceRefresh = deferred();
  const normalDuringForceStarted = deferred();
  const releaseDuringForceNormal = deferred();
  let normalOriginCalls = 0;
  let forceOriginCalls = 0;
  const seenPaths = [];

  t.mock.method(globalThis, "fetch", async (url) => {
    const parsed = new URL(url instanceof Request ? url.url : url.toString());
    if (parsed.hostname === "origin.example.com") {
      if (parsed.searchParams.get("force") === "true") {
        forceOriginCalls += 1;
        forceStarted.resolve();
        await releaseForceRefresh.promise;
        return Response.json({
          url: "https://video.quark.cn/fresh-l2.mp4",
          puus: "fresh-l2",
          playableSizeBytes: 100,
        });
      }
      normalOriginCalls += 1;
      if (normalOriginCalls === 1) {
        return Response.json({
          url: "https://video.quark.cn/stale-l1.mp4",
          puus: "stale-l1",
          playableSizeBytes: 100,
        });
      }
      // T3/T4：强刷进行中发起的普通解析，模拟回源仍返回旧直链 L1 且延迟送达。
      normalDuringForceStarted.resolve();
      await releaseDuringForceNormal.promise;
      return Response.json({
        url: "https://video.quark.cn/stale-l1.mp4",
        puus: "stale-l1",
        playableSizeBytes: 100,
      });
    }
    seenPaths.push(parsed.pathname);
    if (parsed.pathname === "/stale-l1.mp4" && failStale) {
      return new Response(null, { status: 403 });
    }
    return partial("bytes=0-1", Uint8Array.of(7, 8), 100);
  });

  // 预热：缓存写入 L1。
  const warmup = await worker.fetch(mediaRequest("bytes=0-1"), env);
  assert.equal(warmup.status, 206);
  await warmup.arrayBuffer();
  assert.equal(normalOriginCalls, 1);

  // T1-T2：L1 失效返回 403，请求 A 清除 L1 并发起强刷。
  failStale = true;
  const reqA = worker.fetch(mediaRequest("bytes=0-1"), env);
  await forceStarted.promise;
  assert.equal(forceOriginCalls, 1);

  // T3-T4：强刷进行中，请求 B 发起普通解析。
  const reqB = worker.fetch(mediaRequest("bytes=0-1"), env);
  await normalDuringForceStarted.promise;
  assert.equal(normalOriginCalls, 2);

  // T5：请求 A 强刷先完成，写入 L2 并成功返回。
  releaseForceRefresh.resolve();
  const resA = await reqA;
  assert.equal(resA.status, 206);
  assert.deepEqual([...new Uint8Array(await resA.arrayBuffer())], [7, 8]);

  // T6：请求 B 晚到拿到旧直链 L1，绝不得覆盖缓存中的 L2。
  failStale = false;
  releaseDuringForceNormal.resolve();
  const resB = await reqB;
  assert.equal(resB.status, 206);
  await resB.arrayBuffer();

  // 验证下一次请求直接命中缓存中的 fresh-l2，且不再回源。
  const beforeOrigin = normalOriginCalls + forceOriginCalls;
  const resNext = await worker.fetch(mediaRequest("bytes=0-1"), env);
  assert.equal(resNext.status, 206);
  await resNext.arrayBuffer();
  assert.equal(normalOriginCalls + forceOriginCalls, beforeOrigin);
  assert.equal(seenPaths.at(-1), "/fresh-l2.mp4");
});

test("两次并发强刷反向完成时，早发起的旧强刷晚到不得覆盖新强刷结果", async (t) => {
  let failStale = false;
  const f1Started = deferred();
  const releaseF1 = deferred();
  const f2Started = deferred();
  const releaseF2 = deferred();
  const cReachedQuark = deferred();
  const releaseCQuark = deferred();
  let forceCalls = 0;
  let staleHits = 0;
  const seenPaths = [];

  t.mock.method(globalThis, "fetch", async (url) => {
    const parsed = new URL(url instanceof Request ? url.url : url.toString());
    if (parsed.hostname === "origin.example.com") {
      if (parsed.searchParams.get("force") === "true") {
        forceCalls += 1;
        if (forceCalls === 1) {
          f1Started.resolve();
          await releaseF1.promise;
          return Response.json({
            url: "https://video.quark.cn/force-l2.mp4",
            puus: "force-l2",
            playableSizeBytes: 100,
          });
        }
        f2Started.resolve();
        await releaseF2.promise;
        return Response.json({
          url: "https://video.quark.cn/force-l3.mp4",
          puus: "force-l3",
          playableSizeBytes: 100,
        });
      }
      return Response.json({
        url: "https://video.quark.cn/stale-l1.mp4",
        puus: "stale-l1",
        playableSizeBytes: 100,
      });
    }
    seenPaths.push(parsed.pathname);
    if (parsed.pathname === "/stale-l1.mp4" && failStale) {
      staleHits += 1;
      if (staleHits === 2) {
        cReachedQuark.resolve();
        await releaseCQuark.promise;
      }
      return new Response(null, { status: 403 });
    }
    return partial("bytes=0-1", Uint8Array.of(3, 4), 100);
  });

  // 预热缓存写入 L1。
  await (await worker.fetch(mediaRequest("bytes=0-1"), env)).arrayBuffer();

  // 请求 A 和请求 C 同时命中 L1：A 立即 403 发起 F1；C 稍后 403 发起 F2。
  failStale = true;
  const reqA = worker.fetch(mediaRequest("bytes=0-1"), env);
  const reqC = worker.fetch(mediaRequest("bytes=0-1"), env);
  await Promise.all([f1Started.promise, cReachedQuark.promise]);

  // 放行 C 的 403 -> C 发起更新的强刷 F2。
  releaseCQuark.resolve();
  await f2Started.promise;

  // F2 先完成，缓存写入 L3。
  releaseF2.resolve();
  const resC = await reqC;
  assert.equal(resC.status, 206);
  await resC.arrayBuffer();

  // F1 后完成（反向到达），绝不得把缓存回退覆盖为 L2。
  releaseF1.resolve();
  const resA = await reqA;
  assert.equal(resA.status, 206);
  await resA.arrayBuffer();

  // 下一次请求应命中 L3，而非回退到 L2。
  const nextRes = await worker.fetch(mediaRequest("bytes=0-1"), env);
  assert.equal(nextRes.status, 206);
  await nextRes.arrayBuffer();
  assert.equal(seenPaths.at(-1), "/force-l3.mp4");
});

test("缓存自然过期与 403 强刷失败交错时，在途旧普通请求不得复活失效租约", async (t) => {
  let fakeNow = 1_700_000_000_000;
  t.mock.method(Date, "now", () => fakeNow);

  const aReachedQuark = deferred();
  const releaseAQuark = deferred();
  const bOriginStarted = deferred();
  const releaseBOrigin = deferred();
  let normalOriginCalls = 0;
  let forceOriginCalls = 0;
  let firstQuarkCall = true;
  let aQuarkDone = false;
  const seenPaths = [];

  t.mock.method(globalThis, "fetch", async (url) => {
    const parsed = new URL(url instanceof Request ? url.url : url.toString());
    if (parsed.hostname === "origin.example.com") {
      if (parsed.searchParams.get("force") === "true") {
        forceOriginCalls += 1;
        return new Response(null, { status: 502 });
      }
      normalOriginCalls += 1;
      if (normalOriginCalls === 1) {
        return Response.json({
          url: "https://video.quark.cn/expiring-l1.mp4",
          puus: "expiring-l1",
          playableSizeBytes: 100,
        });
      }
      if (normalOriginCalls === 2) {
        bOriginStarted.resolve();
        await releaseBOrigin.promise;
        // 模拟服务端直链缓存尚未刷新，普通解析返回旧 L1。
        return Response.json({
          url: "https://video.quark.cn/expiring-l1.mp4",
          puus: "expiring-l1",
          playableSizeBytes: 100,
        });
      }
      return Response.json({
        url: "https://video.quark.cn/fresh-after-retry.mp4",
        puus: "fresh-after-retry",
        playableSizeBytes: 100,
      });
    }
    seenPaths.push(parsed.pathname);
    if (parsed.pathname === "/expiring-l1.mp4") {
      if (firstQuarkCall) {
        firstQuarkCall = false;
        return partial("bytes=0-1", Uint8Array.of(1, 2), 100);
      }
      if (!aQuarkDone) {
        aQuarkDone = true;
        aReachedQuark.resolve();
        await releaseAQuark.promise;
        return new Response(null, { status: 403 });
      }
      // 故意让请求 B 的旧 L1 拿到 206，严格证明是 setCachedLease 阻止了缓存复活而非后续 403。
      return partial("bytes=0-1", Uint8Array.of(1, 2), 100);
    }
    return partial("bytes=0-1", Uint8Array.of(8, 9), 100);
  });

  // 1. 预热缓存写入 expiring-l1（TTL 60 秒）。
  await (await worker.fetch(mediaRequest("bytes=0-1"), env)).arrayBuffer();
  assert.equal(normalOriginCalls, 1);

  // 2. 请求 A 命中未过期的 expiring-l1，并停在夸克请求阶段。
  const reqA = worker.fetch(mediaRequest("bytes=0-1"), env);
  await aReachedQuark.promise;

  // 3. 时间推进 61 秒导致缓存自然过期；请求 B 发起普通解析（删除了过期缓存条目，停在回源）。
  fakeNow += 61_000;
  const reqB = worker.fetch(mediaRequest("bytes=0-1"), env);
  await bOriginStarted.promise;
  assert.equal(normalOriginCalls, 2);

  // 4. 请求 A 收到 403 -> 此时缓存已为空，但必须推进失效版本；随后强刷失败返回 502。
  releaseAQuark.resolve();
  const resA = await reqA;
  assert.equal(resA.status, 502);
  assert.equal(forceOriginCalls, 1);

  // 5. 请求 B 晚到拿回旧 L1，即使 B 本次拿到 206 也绝不能将已失效的 L1 复活写入缓存。
  releaseBOrigin.resolve();
  const resB = await reqB;
  assert.equal(resB.status, 206);
  await resB.arrayBuffer();
  assert.equal(getLeaseCacheSizeForTests(), 0);

  // 6. 新请求 C 绝不能命中被复活的 expiring-l1，必须回源拿到 fresh-after-retry。
  const resC = await worker.fetch(mediaRequest("bytes=0-1"), env);
  assert.equal(resC.status, 206);
  await resC.arrayBuffer();
  assert.equal(normalOriginCalls, 3);
  assert.equal(seenPaths.at(-1), "/fresh-after-retry.mp4");
});

test("并发持有旧租约的两个请求：迟到 403 不误删已缓存的新租约", async (t) => {
  let failStale = false;
  const f1Started = deferred();
  const releaseF1 = deferred();
  const cReachedQuark = deferred();
  const releaseCQuark = deferred();
  const f2Started = deferred();
  const releaseF2 = deferred();
  let originCalls = 0;
  let forceCalls = 0;
  const seenPaths = [];
  let staleQuarkHits = 0;

  t.mock.method(globalThis, "fetch", async (url) => {
    const parsed = new URL(url instanceof Request ? url.url : url.toString());
    if (parsed.hostname === "origin.example.com") {
      originCalls += 1;
      if (parsed.searchParams.get("force") === "true") {
        forceCalls += 1;
        if (forceCalls === 1) {
          f1Started.resolve();
          await releaseF1.promise;
        } else {
          f2Started.resolve();
          await releaseF2.promise;
        }
        return Response.json({
          url: `https://video.quark.cn/fresh-v${forceCalls}.mp4`,
          puus: `fresh-v${forceCalls}`,
          playableSizeBytes: 100,
        });
      }
      return Response.json({
        url: "https://video.quark.cn/stale-v0.mp4",
        puus: "stale-v0",
        playableSizeBytes: 100,
      });
    }
    seenPaths.push(parsed.pathname);
    if (parsed.pathname === "/stale-v0.mp4" && failStale) {
      staleQuarkHits += 1;
      if (staleQuarkHits === 2) {
        cReachedQuark.resolve();
        await releaseCQuark.promise;
      }
      return new Response(null, { status: 403 });
    }
    return partial("bytes=0-1", Uint8Array.of(5, 6), 100);
  });

  // 预热缓存写入 stale-v0。
  await (await worker.fetch(mediaRequest("bytes=0-1"), env)).arrayBuffer();
  assert.equal(originCalls, 1);

  // 请求 A 和请求 C 同时命中缓存中的 stale-v0；A 立刻收到 403 并开始强刷，C 稍后才收到 403。
  failStale = true;
  const reqA = worker.fetch(mediaRequest("bytes=0-1"), env);
  const reqC = worker.fetch(mediaRequest("bytes=0-1"), env);
  await Promise.all([f1Started.promise, cReachedQuark.promise]);
  assert.equal(forceCalls, 1);

  // 放行 A 的强刷，fresh-v1 写入缓存。
  releaseF1.resolve();
  const resA = await reqA;
  assert.equal(resA.status, 206);
  await resA.arrayBuffer();

  // 此时请求 C 的 stale-v0 迟到返回 403 并进入强刷 F2；它不得误删已缓存的 fresh-v1。
  releaseCQuark.resolve();
  await f2Started.promise;
  const originBeforeD = originCalls;
  const resD = await worker.fetch(mediaRequest("bytes=0-1"), env);
  assert.equal(resD.status, 206);
  await resD.arrayBuffer();
  assert.equal(originCalls, originBeforeD);
  assert.equal(seenPaths.at(-1), "/fresh-v1.mp4");

  // 收尾放行 C 的强刷，确保无悬挂 Promise。
  releaseF2.resolve();
  const resC = await reqC;
  assert.equal(resC.status, 206);
  await resC.arrayBuffer();
});

test("支持 ctx.waitUntil、HEAD 校验与 LRU 访问保活", async (t) => {
  const waited = [];
  const ctx = {
    waitUntil(promise) {
      waited.push(promise);
    },
  };
  const { leases } = mockRelay(t, (range) => partial(range, Uint8Array.of(1, 2)));

  // HEAD 请求不返回正文，不触发 waitUntil 流泵。
  const headRes = await worker.fetch(
    new Request(
      `https://edge.example.com/v/head-video?expires=9999999999&ticket=${"a".repeat(32)}`,
      { method: "HEAD", headers: { range: "bytes=0-1" } },
    ),
    env,
    ctx,
  );
  assert.equal(headRes.status, 206);
  assert.equal(headRes.headers.get("content-length"), "2");
  assert.equal(waited.length, 0);

  // GET 请求触发 ctx.waitUntil，等待流泵完成后无异常。
  const getRes = await worker.fetch(mediaRequest("bytes=0-1", { id: "head-video" }), env, ctx);
  assert.equal(getRes.status, 206);
  assert.equal(waited.length, 1);
  assert.deepEqual([...new Uint8Array(await getRes.arrayBuffer())], [1, 2]);
  await waited[0];

  // LRU 保活：写入 256 个条目后再次访问 video-0，再写入 video-256 应淘汰 video-1 而保留 video-0。
  clearLeaseCacheForTests();
  leases.length = 0;
  for (let i = 0; i < LEASE_CACHE_MAX_ENTRIES; i += 1) {
    await (await worker.fetch(mediaRequest("bytes=0-1", { id: `lru-${i}` }), env)).arrayBuffer();
  }
  const callsAfterFill = leases.length;
  // 访问 lru-0 刷新其 LRU 顺序（应命中缓存，不回源）。
  await (await worker.fetch(mediaRequest("bytes=0-1", { id: "lru-0" }), env)).arrayBuffer();
  assert.equal(leases.length, callsAfterFill);
  // 写入新条目触发淘汰，最旧的 lru-1 应被淘汰。
  await (await worker.fetch(mediaRequest("bytes=0-1", { id: "lru-new" }), env)).arrayBuffer();
  assert.equal(leases.length, callsAfterFill + 1);
  // lru-0 仍命中缓存，lru-1 需要重新回源。
  await (await worker.fetch(mediaRequest("bytes=0-1", { id: "lru-0" }), env)).arrayBuffer();
  assert.equal(leases.length, callsAfterFill + 1);
  await (await worker.fetch(mediaRequest("bytes=0-1", { id: "lru-1" }), env)).arrayBuffer();
  assert.equal(leases.length, callsAfterFill + 2);
});
