import assert from "node:assert/strict";
import test from "node:test";

import { constrainRange, resolveChunkBytes } from "./worker.js";

const chunkBytes = 4 * 1024 * 1024;

test("开放式 Range 会收窄为固定 4 MiB", () => {
  assert.deepEqual(constrainRange("bytes=0-", chunkBytes), {
    header: "bytes=0-4194303",
    constrained: true,
    chunkBytes,
  });
  assert.equal(
    constrainRange("bytes=393216-", chunkBytes).header,
    "bytes=393216-4587519",
  );
});

test("大范围会收窄，小范围保持原样", () => {
  assert.equal(
    constrainRange("bytes=10-9999999", chunkBytes).header,
    "bytes=10-4194313",
  );
  assert.deepEqual(constrainRange("bytes=10-99", chunkBytes), {
    header: "bytes=10-99",
    constrained: false,
    chunkBytes,
  });
});

test("后缀、多段和非法 Range 不做猜测", () => {
  for (const value of ["bytes=-1024", "bytes=0-1,4-5", "broken"]) {
    assert.deepEqual(constrainRange(value, chunkBytes), {
      header: value,
      constrained: false,
      chunkBytes,
    });
  }
});

test("分片大小采用安全默认值并限制上下界", () => {
  assert.equal(resolveChunkBytes(undefined), chunkBytes);
  assert.equal(resolveChunkBytes("bad"), chunkBytes);
  assert.equal(resolveChunkBytes("1"), 64 * 1024);
  assert.equal(resolveChunkBytes(String(32 * 1024 * 1024)), 16 * 1024 * 1024);
});
