import assert from "node:assert/strict";
import { webcrypto } from "node:crypto";
import test from "node:test";

import worker, { constrainRange, matchesContentRange, resolveChunkBytes } from "./worker.js";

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
