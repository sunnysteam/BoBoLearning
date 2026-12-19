# 菠萝乐园边缘中转

Cloudflare Worker 只负责转发夸克媒体固定 Range 分片。浏览器拿到的是 Service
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

Service 的内部边缘租约会同时返回探测后的 `playableSizeBytes`。Worker 默认把浏览器
的开放式、有限和后缀单段 Range 同时限制在有效视频长度与最大 4 MiB 内，并在响应中
附加 `X-BoBo-Edge-Chunked: 1`。可以通过 `EDGE_CHUNK_BYTES` 调整分片大小，允许范围为
64 KiB 至 16 MiB；多段和非法 Range 返回标准 `416`。

Worker 会先完整接收并核对单片长度和 `Content-Range`，再返回给浏览器。网络中断、
`408`、`429` 或 `5xx` 对同一 Range 最多尝试 3 次，鉴权失效则刷新一次短效租约；响应
中的总长度统一改写为有效视频长度，因此不会读到 MP4 末尾的设备私有调试数据。原网盘
文件不会被修改或截断。

当前仍保持 `Cache-Control: private, no-store`，只在单次请求内暂存最多一个分片以便
安全校验和重试，不缓存整文件。
