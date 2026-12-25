# 菠萝乐园边缘中转

Cloudflare Worker 只负责流式转发夸克媒体固定 Range 分片。浏览器拿到的是 Service
签发的短时播放地址，不会接触夸克 URL 或 `__puus`。

Worker 变量：

- `ORIGIN_API_BASE`：`https://wx.jiayuntong.com:5172/server/api/v1/`
- `ALLOWED_ORIGIN`：`https://wx.jiayuntong.com:5172`
- `EDGE_CHUNK_BYTES` 控制常规分片上限，默认 8 MiB，允许 64 KiB 至 16 MiB。
- `EDGE_INITIAL_CHUNK_BYTES` 控制首片上限，默认取 2 MiB 和常规上限中的较小值，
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

无 Range 或开放式 `bytes=0-` 使用首片上限（默认 2 MiB）。其他单段请求（包括指定
结束位置及后缀）使用常规上限（默认 8 MiB）。响应中的 `X-BoBo-Edge-Chunk-Bytes`
表示本次上限，`Content-Length` 表示实际长度。所有分片都会裁到 Service 租约中的
`playableSizeBytes`，多段、非法或越界 Range 返回 `416`。

每次回源领取租约独立限时 12 秒。Worker 在单实例进程内存内对已通过 Service 验证
的租约按完整复合键 `(id, expires, ticket)` 短期缓存，最长 60 秒且绝不超过票据
过期前 65 秒（覆盖服务端 60 秒时钟偏差容忍），上限 256 条，不落盘、不写日志。
收到 `401`、`403` 或 `412` 时仅在缓存仍命中该失败租约时置为失效并阻断旧普通
请求覆盖，再在仍有重试机会时最多强制刷新一次租约。

响应头校验通过后，Worker 通过 `FixedLengthStream` 边收边发流式透传分片正文，
首字节无需等待整片下载完成即可抵达浏览器。响应提交前保留状态码、`Content-Range`
与 `Content-Length` 校验及最多 3 次尝试（响应头超时 20 秒）；提交 `206` 后按
单次读取 20 秒空闲超时监控，严禁向客户端输出超过 `expectedLength` 的字节（超长
立刻取消上游并终止流），短读或客户端断开时终止正文流，由前端播放器自动续载或
回退接管。响应中的总长度统一改写为有效视频长度，避免返回 MP4 私有尾部。原网盘
文件保持不变。

响应保持 `Cache-Control: private, no-store`，不缓存媒体正文。
