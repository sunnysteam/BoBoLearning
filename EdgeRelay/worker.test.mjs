import assert from "node:assert/strict";
import { webcrypto } from "node:crypto";
import test from "node:test";

import worker, {
  constrainRange, matchesContentRange, resolveChunkBytes, resolveInitialChunkBytes,
} from "./worker.js";

if (!globalThis.crypto) {
  Object.defineProperty(globalThis, "crypto", { value: webcrypto });
}

const chunkBytes = 4 * 1024 * 1024;
const playableSizeBytes = 10 * 1024 * 1024 + 123;

test("开放式 Range 会收窄为固定 4 MiB", () => {
  assert.deepEqual(constrainRange("bytes=0-", chunkBytes, playableSizeBytes), {
    header: "bytes=0-4194303",
    constrained: true,
    chunkBytes,
    start: 0,
    end: 4194303,
    expectedLength: chunkBytes,
    unsatisfiable: false,
  });
  assert.equal(
    constrainRange("bytes=393216-", chunkBytes, playableSizeBytes).header,
    "bytes=393216-4587519",
  );
});

test("大范围会收窄，小范围保持原样", () => {
  assert.equal(
    constrainRange("bytes=10-9999999", chunkBytes, playableSizeBytes).header,
    "bytes=10-4194313",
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
  assert.equal(plan.header, "bytes=0-4194303");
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

test("Worker 在完整响应前重试临时失败并改写为有效总长度", async () => {
  const originalFetch = globalThis.fetch;
  const upstreamRanges = [];
  let upstreamAttempts = 0;
  globalThis.fetch = async (input, init = {}) => {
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
  };
  try {
    const response = await worker.fetch(
      new Request(
        `https://edge.example.com/v/video?expires=9999999999&ticket=${"a".repeat(32)}`,
        { headers: { range: "bytes=2-5", origin: "https://app.example.com" } },
      ),
      {
        ORIGIN_API_BASE: "https://origin.example.com/api/v1/",
        EDGE_SHARED_SECRET: "s".repeat(32),
        ALLOWED_ORIGIN: "https://app.example.com",
      },
    );

    assert.equal(response.status, 206);
    assert.equal(response.headers.get("content-range"), "bytes 2-5/8");
    assert.equal(response.headers.get("x-bobo-edge-attempts"), "2");
    assert.deepEqual(upstreamRanges, ["bytes=2-5", "bytes=2-5"]);
    assert.deepEqual([...new Uint8Array(await response.arrayBuffer())], [2, 3, 4, 5]);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

const env = {
  ORIGIN_API_BASE: "https://origin.example.com/api/v1/",
  EDGE_SHARED_SECRET: "s".repeat(32),
  ALLOWED_ORIGIN: "https://app.example.com",
};

function mediaRequest(range, signal) {
  return new Request(
    `https://edge.example.com/v/video?expires=9999999999&ticket=${"a".repeat(32)}`,
    { headers: range ? { range } : {}, signal },
  );
}

function mockRelay(t, media, refreshResult = playableSizeBytes) {
  const leases = [];
  const ranges = [];
  t.mock.method(globalThis, "fetch", async (url, init) => {
    if (url.hostname === "origin.example.com") {
      const force = url.searchParams.get("force") === "true";
      leases.push(force);
      if (force && refreshResult instanceof Response) return refreshResult;
      return Response.json({
        url: "https://video.quark.cn/test.mp4",
        puus: "temporary",
        playableSizeBytes: force ? refreshResult : playableSizeBytes,
      });
    }
    const range = init.headers.get("range");
    ranges.push(range);
    return media(range, ranges.length, init.signal);
  });
  return { leases, ranges };
}

function partial(range, body) {
  return new Response(body, {
    status: 206,
    headers: { "content-range": `${range.replace("=", " ")}/${playableSizeBytes}` },
  });
}

test("首片配置受常规分片上限约束，显式结束位置仍使用常规上限", () => {
  assert.equal(resolveInitialChunkBytes(undefined, 131072), 131072);
  assert.equal(resolveInitialChunkBytes("bad", chunkBytes), 1048576);
  assert.equal(resolveInitialChunkBytes("1", chunkBytes), 65536);
  assert.equal(resolveInitialChunkBytes("9999999", chunkBytes), chunkBytes);
  assert.equal(constrainRange("bytes=0-2000000", chunkBytes, playableSizeBytes, 65536).end, 2000000);
});

test("Worker 无 Range 和开放式首片默认 1 MiB，后续 4 MiB，并支持首片配置", async (t) => {
  const { ranges } = mockRelay(t, (range) => {
    const [start, end] = range.slice(6).split("-").map(Number);
    return partial(range, new Uint8Array(end - start + 1));
  });
  for (const [range, expected, config] of [
    [null, 1048576, env],
    ["bytes=0-", 1048576, env],
    ["bytes=1048576-", chunkBytes, env],
    ["bytes=0-", 131072, { ...env, EDGE_INITIAL_CHUNK_BYTES: "131072" }],
  ]) {
    const response = await worker.fetch(mediaRequest(range), config);
    assert.equal(response.status, 206);
    assert.equal(response.headers.get("x-bobo-edge-chunk-bytes"), String(expected));
    assert.equal(response.headers.get("content-length"), String(expected));
    assert.equal((await response.arrayBuffer()).byteLength, expected);
  }
  assert.deepEqual(ranges, [
    "bytes=0-1048575", "bytes=0-1048575", "bytes=1048576-5242879", "bytes=0-131071",
  ]);
});

test("无长度分片超限立刻取消，短读重试，完整分片才返回", { timeout: 3000 }, async (t) => {
  const events = [];
  const { ranges } = mockRelay(t, (range, attempt) => {
    events.push(attempt);
    if (attempt === 1) {
      return partial(range, new ReadableStream({
        start(controller) {
          controller.enqueue(Uint8Array.of(2, 3, 4, 5));
          controller.enqueue(Uint8Array.of(6));
          // 保持流打开，等待读取器主动取消。
        },
        cancel() { events.push("取消"); },
      }));
    }
    if (attempt === 2) return partial(range, Uint8Array.of(2, 3));
    return partial(range, Uint8Array.of(2, 3, 4, 5));
  });
  const response = await worker.fetch(mediaRequest("bytes=2-5"), env);
  assert.equal(response.status, 206);
  assert.deepEqual([...new Uint8Array(await response.arrayBuffer())], [2, 3, 4, 5]);
  assert.deepEqual(events, [1, "取消", 2, 3]);
  assert.deepEqual(ranges, Array(3).fill("bytes=2-5"));
});

test("刷新租约缩短有效长度后重算上游范围和下游响应头", async (t) => {
  const { ranges, leases } = mockRelay(t, (range, attempt) => attempt === 1
    ? new Response(null, { status: 403 })
    : partial(range, Uint8Array.of(4, 5)), 6);
  const response = await worker.fetch(mediaRequest("bytes=4-9"), env);
  assert.equal(response.status, 206);
  assert.deepEqual(leases, [false, true]);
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
  assert.deepEqual(leases, [false, true]);
  assert.deepEqual(ranges, ["bytes=2-5"]);
});

test("刷新后起点越界立即返回最新长度的 416", async (t) => {
  const { ranges, leases } = mockRelay(t, () => new Response(null, { status: 412 }), 4);
  const response = await worker.fetch(mediaRequest("bytes=4-9"), env);
  assert.equal(response.status, 416);
  assert.equal(response.headers.get("content-range"), "bytes */4");
  assert.deepEqual(leases, [false, true]);
  assert.deepEqual(ranges, ["bytes=4-9"]);
});

test("租约请求独立等待 5 秒后取消并返回 502", { timeout: 8000 }, async (t) => {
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
  assert.ok(elapsed >= 4900 && elapsed < 7500, `租约耗时 ${elapsed} ms`);
});

test("客户端读取中取消会终止等待中的流且不再重试", { timeout: 2000 }, async (t) => {
  const client = new AbortController();
  let cancelled = false;
  let upstreamSignal;
  const { ranges, leases } = mockRelay(t, (range, _, signal) => {
    upstreamSignal = signal;
    return partial(range, new ReadableStream({
      start(controller) {
        controller.enqueue(Uint8Array.of(0));
        setTimeout(() => client.abort(), 10);
      },
      cancel() { cancelled = true; },
    }));
  });
  await assert.rejects(worker.fetch(mediaRequest("bytes=0-2", client.signal), env), { name: "AbortError" });
  assert.ok(upstreamSignal.aborted);
  assert.ok(cancelled);
  assert.deepEqual(leases, [false]);
  assert.deepEqual(ranges, ["bytes=0-2"]);
});

test("退避期间客户端取消后不再请求上游或刷新租约", async (t) => {
  const client = new AbortController();
  const { ranges, leases } = mockRelay(t, () => {
    setTimeout(() => client.abort(), 10);
    return new Response(null, { status: 503 });
  });
  await assert.rejects(worker.fetch(mediaRequest("bytes=0-2", client.signal), env), { name: "AbortError" });
  assert.deepEqual(leases, [false]);
  assert.deepEqual(ranges, ["bytes=0-2"]);
});

test("第三次尝试才收到 403 时不再领取租约", async (t) => {
  const { ranges, leases } = mockRelay(t, (_, attempt) =>
    new Response(null, { status: attempt === 3 ? 403 : 503 }));
  const response = await worker.fetch(mediaRequest("bytes=0-2"), env);
  assert.equal(response.status, 502);
  assert.deepEqual(leases, [false]);
  assert.deepEqual(ranges, Array(3).fill("bytes=0-2"));
});
