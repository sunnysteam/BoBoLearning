# 菠萝乐园边缘中转

Cloudflare Worker 只负责流式转发夸克媒体 Range 请求。浏览器拿到的是 Service
签发的短时播放地址，不会接触夸克 URL 或 `__puus`。

Worker 变量：

- `ORIGIN_API_BASE`：`https://wx.jiayuntong.com:5172/server/api/v1/`
- `ALLOWED_ORIGIN`：`https://wx.jiayuntong.com:5172`
- `EDGE_SHARED_SECRET`：Secret 类型；与服务器 `.env` 的
  `BOBO_EDGE_SHARED_SECRET` 完全一致，至少 32 字节。

Service 变量：

- `BOBO_EDGE_RELAY_BASE_URL`：Worker 的 `https://*.workers.dev/` 地址。
- `BOBO_EDGE_SHARED_SECRET`：与 Worker Secret 相同。
- `BOBO_EDGE_TICKET_TTL_SECS`：默认 7200 秒。

Worker 默认把浏览器的开放式或超大单段 Range 收窄为最大 4 MiB，并在响应中
附加 `X-BoBo-Edge-Chunked: 1`。可以通过 `EDGE_CHUNK_BYTES` 调整分片大小，允许
范围为 64 KiB 至 16 MiB。后缀 Range、多段 Range 和非法 Range 不做猜测，继续
原样转发。

当前仍保持 `Cache-Control: private, no-store`，只验证固定分片、拖动、重试和公网
速度，不缓存整文件。
