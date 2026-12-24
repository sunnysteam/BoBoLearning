# 菠萝乐园边缘中转

Cloudflare Worker 只负责转发夸克媒体固定 Range 分片。浏览器拿到的是 Service
签发的短时播放地址，不会接触夸克 URL 或 `__puus`。

Worker 变量：

- `ORIGIN_API_BASE`：`https://wx.jiayuntong.com:5172/server/api/v1/`
- `ALLOWED_ORIGIN`：`https://wx.jiayuntong.com:5172`
- `EDGE_CHUNK_BYTES` 控制常规分片上限，默认 4 MiB，允许 64 KiB 至 16 MiB。
- `EDGE_INITIAL_CHUNK_BYTES` 控制首片上限，默认取 1 MiB 和常规上限中的较小值，
  允许 64 KiB 至常规上限。两个分片变量均按字节填写。
- `EDGE_SHARED_SECRET`：Secret 类型；与服务器 `.env` 的
  `BOBO_EDGE_SHARED_SECRET` 完全一致，至少 32 字节。

Service 变量：

- `BOBO_EDGE_RELAY_BASE_URL`：Worker 的 `https://*.workers.dev/` 地址。
- `BOBO_EDGE_SHARED_SECRET`：与 Worker Secret 相同。
- `BOBO_EDGE_TICKET_TTL_SECS`：默认 7200 秒。

部署时将 Cloudflare Worker 的 `compatibility_date` 设为 `2026-11-17` 或更晚，
较早日期需在 `compatibility_flags` 中加入 `enable_request_signal`。请勿启用
`disable_request_signal`。这样浏览器断开时，Worker 才能通过 `request.signal`
停止领取租约、拉取分片和等待重试。详见 [Cloudflare 兼容性说明](https://developers.cloudflare.com/workers/configuration/compatibility-flags/#enable-requestsignal-for-incoming-requests)。

无 Range 或开放式 `bytes=0-` 使用首片上限。其他单段请求（包括指定结束位置及后缀）
使用常规上限。响应中的 `X-BoBo-Edge-Chunk-Bytes` 表示本次上限，`Content-Length`
表示实际长度。所有分片都会裁到 Service 租约中的 `playableSizeBytes`，多段、非法
或越界 Range 返回 `416`。

每次领取租约独立限时 5 秒。Worker 按计划长度预分配缓冲，超长立即取消，核对
单片长度和 `Content-Range` 后才返回正文。网络中断、分片不完整、`408`、`429` 或
`5xx` 最多尝试 3 次。收到 `401`、`403` 或 `412` 且还有重试机会时，最多刷新一次
租约。有效长度变化时按原请求重新计算范围，越界立即返回带最新总长度的 `416`。
响应中的总长度统一改写为有效视频长度，避免返回 MP4 私有尾部。原网盘文件保持不变。

当前仍保持 `Cache-Control: private, no-store`，只在单次请求内暂存最多一个分片以便
安全校验和重试，不缓存整文件。
