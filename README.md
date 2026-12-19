# 菠萝乐园

菠萝乐园是一个面向儿童的轻量内容应用，首页包含菠萝早教、菠萝视频和菠萝相册三个分类。菠萝早教由 Rust 服务自动发现新增 MP4；菠萝视频和菠萝相册由 Service 安全接入单一云端网盘来源的 `/菠萝乐园`。百度视频支持 Android 安全直连与 Web 代理，夸克图片和视频在 Android、Web 均由 Service 代理并自动续期 Cookie。客户端统一提供响应式内容网格、视频播放和图片大图浏览。

视频详情与相册共用暗色沉浸工具栏和轻量圆形按钮。视频使用静态封面模糊背景，底部显示文件名、限宽播放控件和全屏按钮；Web 使用浏览器原生全屏，Android 使用沉浸式系统全屏，退出后恢复普通布局。手机上下滑切换视频，照片仍左右滑，桌面均提供左右按钮；视频播放完成后在当前分类内自动续播下一条，最后一条不循环。Web 对结束、缓冲和重播反馈做互斥处理，并关闭视频控制层透明度过渡，避免播放结束时出现图层残影。

## 推荐部署方式

准备 Docker Desktop（支持 Docker Compose V2），首次启动先复制配置并填写初始用户密码：

```powershell
Copy-Item .env.example .env
# 编辑 .env，为 BOBO_INITIAL_PASSWORD 设置实际密码。
```

然后在仓库根目录执行：

```powershell
docker compose up --build -d
docker compose ps
```

两个容器健康后访问前端 <http://localhost:5170>；后端接口独立发布在 <http://localhost:5171>。停止服务：

```powershell
docker compose down
```

默认配置具有以下特点：

- Flutter Web 与 Rust Service 分别构建并运行在 `client`、`service` 两个容器中。
- Client 使用 Nginx 托管 Web，并把同源 `/api`、`/healthz` 代理到 Service。
- Web 与 Android 首次访问需要登录；首次启动初始化一个基线账号，管理员可在 SQLite 中追加少量账号。Web 使用 HttpOnly Cookie，Android 使用本地保存的长期会话令牌。
- 宿主机 `Service/data` 可写映射到容器 `/app/data`，SQLite 数据库不会进入镜像或 Git；数据库同时保存 Argon2 用户密码哈希和会话令牌摘要。
- 宿主机 `Service/media` 作为新增内容收件箱映射到容器 `/app/media`，媒体不会进入镜像。
- 宿主机 `Service/updates` 只读映射到容器 `/app/updates`，升级 APK 不会进入镜像。
- 宿主机 `Service/baidu-auth` 与 `Service/quark-auth` 可写映射到容器独立授权目录，OAuth 令牌和 Cookie 不会进入镜像或 Git。
- 自动封面保存在 Docker 命名卷 `/app/cover-cache`，不会修改宿主机媒体文件。
- HLS/CMAF 正式资产由宿主机 `Service/hls-cache` 映射到 `/app/hls-cache`，可直接查看、备份和迁移。正式 Compose 默认处理收件箱中的全部新增视频；将 `BOBO_HLS_PREWARM_LIMIT` 设为正整数可限制单次排队数量。
- 两个容器均以非 root 用户运行，根文件系统只读，并禁用新增权限。
- 容器每 10 秒进行一次兜底扫描；文件系统事件正常时会更快更新。
- 前端健康检查地址为 <http://localhost:5170/healthz>，后端直连健康检查地址为 <http://localhost:5171/healthz>。

## 私有用户访问与 SQLite

部署配置中的 `BOBO_INITIAL_USERNAME` 与 `BOBO_INITIAL_PASSWORD` 用于首次创建基线账号。密码只在初始化时生成 Argon2 哈希，数据库不会保存明文；同名账号已存在时，后续修改环境变量不会覆盖密码。管理员可直接向 SQLite 追加少量账号，但当前没有自主注册、找回密码和用户管理入口。登录页不会预填固定账号，账号和密码初始均为空。

默认会话有效期为 180 天，可通过 `BOBO_SESSION_DAYS` 调整。Web 登录会获得 `Secure + HttpOnly + SameSite=Lax` Cookie，令牌不写入浏览器持久存储，API、原生视频和 HLS 子请求统一依赖 Cookie；Android 保存后端会话令牌，并为本站 API、图片和代理视频添加 Bearer Token。受保护媒体只允许私有缓存，连续失败登录会渐进等待，正常登录不需要验证码。

`Service/data` 必须由 Service 容器用户 `10001:10001` 写入。备份时应把 `bobo.db`、`bobo.db-wal` 和 `bobo.db-shm` 视为同一份数据；更稳妥的方式是先停止 Service 再复制整个目录。不要把该目录提交 Git，也不要烘焙进镜像。

## 评论与回复

早教视频、云端视频和照片详情的收藏按钮下方有玻璃评论入口，右上角显示包含回复的总数（超过 99 显示 `99+`）。窄屏从底部展开，宽度达到 768px 时改为右侧抽屉。评论展示当前昵称，回复缩进显示在对应主评论下，多级回复保持同层并用“回复 @昵称”标明对象，不重复引用原文。全部评论一次加载，不分页，支持失败重试和登录会话内草稿保留。视频打开评论时暂停，关闭后按原播放状态恢复。

`GET /api/v1/comments/count` 读取数量，`GET /api/v1/comments` 返回当前资源的完整 `items/total` 列表，`POST /api/v1/comments` 发表或回复；均复用现有会话鉴权。资源键为 `category/source/mediaId`，发送正文 `content` 限 1–500 字，回复使用 `parentId`，`requestId` 用于幂等重试。作者由服务端会话确定，客户端不能指定作者。

服务启动会事务升级 SQLite 至结构版本 4，保留用户、昵称、会话和收藏。评论和回复随数据库持久化；发布前应备份数据库，回滚旧服务也需要对应的数据库备份。

## 投放新增视频

`Service/media` 是新增内容收件箱。一个文件夹内可以放多个视频，也可以创建任意层级的子文件夹。封面图片是可选的：

```text
Service/media/
├── 动物世界/
│   ├── 01-认识小猫.mp4
│   ├── 01-认识小猫.webp
│   └── 02-认识小狗.mp4        # 无图片时自动截取封面
└── 颜色启蒙/
    └── 01-认识红色.mp4
```

每个包含视频的文件夹会自动成为首页分类，嵌套目录显示完整相对路径，例如 `启蒙/英语`；直接放在媒体根目录的视频统一显示在“未分类”。播放器上下滑只切换当前文件夹中的视频，不会跨分类串播。

首页的每个分类可独立横向滚动，最多占用 5 个位置。分类不超过 4 个视频时全部显示；超过 4 个时首页显示前 4 个视频，第 5 个位置显示“查看更多”。点击后进入带返回键的完整文件夹页面，以响应式网格平铺该分类的全部视频。首次加载期间会显示与分类书架结构一致的骨架屏。

视频支持 `.mp4`；人工封面支持 `.webp`、`.png`、`.jpg`、`.jpeg`，必须与视频位于同一文件夹且基础文件名完全相同。人工封面始终优先；缺少人工封面时，后端默认截取第 3 秒画面并生成 `640×360` WebP，短视频会回退到首帧。截帧失败时使用应用默认封面，视频仍会进入列表。

文件复制完成后，默认在 15 秒内自动反映到列表，无需重启容器。HLS 分片、正式封面和 `asset.json` 完整发布后，服务会删除对应源 MP4 和同名人工封面；转码失败时保留源文件。网页已经打开时，请下拉刷新或刷新浏览器以获取新列表。

新转码的正式资产保存在 `Service/hls-cache/{原分类文件夹}/{视频ID}/{版本}/`；嵌套分类保留完整层级，根目录视频写入 `未分类/`。每个版本包含 `index.m3u8`、`init.mp4`、`seg_*.m4s`、封面和 `asset.json`。服务重启后从元数据恢复目录，不会重新转码已有内容；视频 ID、版本和播放 URL 不因资产整理而变化。该目录是清理源文件后的内容权威来源，必须纳入备份。

```text
Service/hls-cache/
├── 佩奇教你说英语 幼儿早教英语启蒙动画（全23集）【中英双语】/
│   └── {视频ID}/{版本}/...
├── 贝乐虎早教儿歌动画合集209课/
│   └── {视频ID}/{版本}/...
└── 未分类/
    └── {视频ID}/{版本}/...
```

### 整理旧版转码目录

新版服务兼容旧的 `{视频ID}/{版本}/`，不会在启动时擅自搬动正式资产。旧资产需执行一次显式整理；工具只移动完整视频目录，不复制重转、不修改元数据、不合并、不覆盖。目标已存在、内容不完整或路径不安全时拒绝执行。

先使用包含本次修改的新版可执行文件做只读预览（本地在 `Service` 目录执行）：

```powershell
cargo run --locked -- --migrate-hls-folders ./hls-cache
```

生产整理顺序：构建新版 `bobo-learning-service:0.2.5` 镜像 → 停止旧 Service → 备份完整 `Service/hls-cache` 并核对备份 → 使用新版工具预览 → 执行整理 → 启动新版 Service。**不要在旧 Service 运行期间整理；旧版 Service 不能识别分类后的目录。** 本功能只涉及 Service，不要求重新发布 Web 或 Android。可先在仓库根目录执行 `docker build -f Service/Dockerfile -t bobo-learning-service:0.2.5 .` 准备镜像。

Compose 已指向包含本次修改的新版镜像时，在部署根目录执行：

```sh
docker compose stop service
# 在此完成整个资产库的独立备份并核对；不能仅备份元数据。
docker compose run --rm --no-deps service --migrate-hls-folders /app/hls-cache
docker compose run --rm --no-deps service --migrate-hls-folders /app/hls-cache --apply --service-stopped
docker compose up -d --no-build service
```

执行前后逐文件核验 SHA-256 和长度，持久化日志为资产库根目录的 `.hls-folder-migration-*.jsonl`；异常时尝试按相反顺序回移，禁止覆盖。进程被强制中断时可能新旧目录并存，新版服务仍可读取两种布局，停服后可再次预览继续整理。若需要回滚到旧 Service，必须先根据备份或整理日志恢复旧目录布局。日志和锁文件不要在任务运行时删除。

整理后可按分类整体管理。下架前先停止服务，将明确选中的分类目录移到 **`hls-cache` 之外的备份目录**，再启动服务、刷新客户端确认；保留备份比直接删除更安全。仅在资产库内部改分类名不受支持（分类名须与 `asset.json` 原路径一致）；不要把备份留在库内，也不要删除仍在转码的目录。在线资产变化同时由文件事件和默认 10 秒周期扫描同步；删除源文件已清理的正式资产无法自动恢复。

查看自动发现日志：

```powershell
docker compose logs --follow service
```

## 网盘视频和相册的排序

百度和夸克都可以直接上传手机和微信文件。服务端将能识别的文件名统一成 `VID_年月日_时分秒` 或 `IMG_年月日_时分秒` 格式，保留毫秒、序号和扩展名。现有客户端按展示名倒序排列，同一列表里较新的内容排在前面。

| 网盘原名 | 客户端详情展示名 |
| --- | --- |
| `video_1797669857822.mp4` | `VID_20261219_164417_822.mp4` |
| `微信图片_20261219170929_466_53.jpg` | `IMG_20261219_170929_466_53.jpg` |

微信文件名中的 13 位毫秒时间戳按北京时间换算，已有的年月日时分秒直接使用。这个时间可能是微信保存时间。服务端不下载媒体读取拍摄时间，也不修改网盘文件。无法识别时间的文件保留原名，仍按名称排序。

## 百度网盘直连

百度网盘中的目标目录是“我的网盘”下的 `菠萝乐园`，开放 API 路径必须写成 `/菠萝乐园`，不能包含界面上的“我的网盘”。只读取这一层的直接子文件，视频进入“菠萝视频”，图片进入“菠萝相册”。

相册大图沿用打开时的文件顺序：手机左滑下一张、右滑上一张，桌面宽度达到 1024px 时显示左右按钮，也支持左右方向键；照片上下滑不切换，视频仍保留上下滑。双击或双指可放大照片，放大后拖动查看细节、还原后恢复左右翻页。详情页先显示缩略图，再渐入清晰原图；等待超过 8 秒提示慢网络，超过 30 秒显示失败并允许重试。当前原图就绪后只预取下一张，不批量下载整本相册。

在 `.env` 中填写开放平台应用的 `BAIDU_NETDISK_APP_KEY`、`BAIDU_NETDISK_SECRET_KEY`，并配置：

```dotenv
BOBO_BAIDU_AUTH_HOST_PATH=./Service/baidu-auth
BOBO_BAIDU_ENABLED=true
BOBO_BAIDU_ROOT_PATH=/菠萝乐园
BOBO_BAIDU_CACHE_SECS=60
BOBO_BAIDU_LINK_CACHE_SECS=300
BOBO_BAIDU_RANGE_CACHE_SECS=120
BOBO_BAIDU_RANGE_PREFETCH_BYTES=4194304
BOBO_BAIDU_RANGE_CACHE_MAX_BYTES=67108864
```

首次启用或授权失效时运行设备码授权：

```powershell
docker compose run --rm service --authorize-baidu
```

按中文提示在浏览器确认后，令牌会写入已忽略的 `Service/baidu-auth/token.json`。Service 会在访问令牌到期前使用刷新令牌自动续期；任何百度凭证或令牌都不会发给 Flutter 客户端。Android 只会在请求本站 `directContentUrl` 时收到不含 `access_token` 的短期 CDN 307 跳转。

列表接口为 `GET /api/v1/cloud/videos` 和 `GET /api/v1/cloud/photos`，每条内容同时提供 `contentUrl` 代理入口和 `directContentUrl` 安全跳转入口。V3.1 用户鉴权启用后 Android 与 Web 视频都使用 `contentUrl`，避免本站 Bearer Token 随 307 跳转发送给百度 CDN；无应用鉴权的历史模式仍保留 Android `directContentUrl` 能力。缩略图和图片始终经 Service 流式代理。

Service 将不含令牌的最终 CDN 地址缓存 300 秒，避免每个 Range 都重复调用元数据接口和解析跳转。Web 代理收到有限单段 Range 后异步预读其后相邻 4 MiB，命中后直接从内存返回 `206`；默认缓存 TTL 为 120 秒、总上限为 64 MiB，后台最多同时预读 4 块，不落盘、不开启首包前同步缓冲。开放结尾、多段、`HEAD` 和预读失败不会触发缓存，仍按流式代理处理。上述四个参数均可通过对应 `BOBO_BAIDU_*` 环境变量调整，设为 `0` 可关闭相关缓存或预读。

### 夸克网盘（Cookie 首次录入）

夸克与百度共用现有 `/api/v1/cloud/*` 客户端契约，但同一时间只能启用一个来源。图片继续由 Service 代理；Android 视频领取短效最小租约后通过本机回环代理按 4 MiB 固定 Range 直连夸克，Web 视频则优先经 Cloudflare Worker 边缘中转并保留 Service 回退。Worker 会把浏览器开放式、有限或后缀单段 Range 同时限制在服务端探测的有效视频长度与最大 4 MiB 内，完整校验单片后再响应，临时断流对同一 Range 自动重试；媒体字节不经过 134。Service 回退链路仍支持 4 MiB、3 路并发分片预取。对部分华为手机录制的 MP4，Service 会识别 `mdat` 之后追加的 `debugVideoInfo` 私有数据，Android 本机代理、Web Worker 与 Service 回退链路都只在播放响应中隐藏该尾部并重写长度，原网盘文件不会被修改或截断。

1. 登录夸克网盘网页版，打开浏览器开发者工具，在 Network 中选择任意已登录的网盘请求，复制 Request Headers 里的完整 `Cookie` 值。
2. 创建 `Service/quark-auth/cookie.txt`，把完整 Cookie 粘贴为单独一行；不要粘贴到 `.env`、源码或聊天记录。Linux 部署需确保授权目录和文件可由容器用户 `10001:10001` 写入。
3. 在 `.env` 中关闭百度并启用夸克：

```dotenv
BOBO_BAIDU_ENABLED=false
BOBO_QUARK_AUTH_HOST_PATH=./Service/quark-auth
BOBO_QUARK_ENABLED=true
BOBO_QUARK_ROOT_PATH=/菠萝乐园
BOBO_QUARK_CACHE_SECS=60
BOBO_QUARK_LINK_CACHE_SECS=120
```

Service 会递归读取目标目录中的图片和视频，并在每次 API 或媒体响应后自动合并 `Set-Cookie`、持久化更新后的 Cookie。认证失败或 CDN 临时地址失效时会自动刷新凭据并重试一次；只有完整网页登录态真正失效时，才需要重新复制 Cookie。`cookie.txt` 已被 Git 与 Docker 构建上下文忽略，容器通过可写 bind mount 使用它。

## 自定义端口和资源目录

复制 `.env.example` 为 `.env`，按需设置：

```dotenv
BOBO_WEB_PORT=5170
BOBO_API_PORT=5171
BOBO_PUBLIC_API_BASE_URL=https://wx.jiayuntong.com:5172/server/
BOBO_DATA_HOST_PATH=./Service/data
BOBO_INITIAL_USERNAME=yxb
BOBO_INITIAL_PASSWORD=请设置实际密码
BOBO_SESSION_DAYS=180
BOBO_MEDIA_HOST_PATH=G:/BoBoMedia
BOBO_HLS_HOST_PATH=G:/BoBoHlsAssets
BOBO_UPDATE_HOST_PATH=G:/BoBoUpdates
BOBO_BAIDU_AUTH_HOST_PATH=./Service/baidu-auth
BOBO_COVER_CAPTURE_SECS=3
BOBO_HLS_PREWARM_LIMIT=0
```

APK 与 Web 的默认正式服务根地址均为 `https://wx.jiayuntong.com:5172/server/`，客户端会自动补齐 `api/v1/`。外层 Nginx 的 `/server/` 会去掉此前缀并转发到 Rust Service。`BOBO_PUBLIC_API_BASE_URL` 可在构建 Web 镜像时覆盖该地址。

`BOBO_DATA_HOST_PATH`、`BOBO_MEDIA_HOST_PATH`、`BOBO_HLS_HOST_PATH`、`BOBO_UPDATE_HOST_PATH`、`BOBO_BAIDU_AUTH_HOST_PATH` 和 `BOBO_QUARK_AUTH_HOST_PATH` 必须指向已经存在的目录。Compose 不会替你创建目录，路径错误会直接启动失败，从而避免误挂载空目录。Windows Docker Desktop 需允许 Docker 访问对应盘符。

自动封面中间缓存由 Compose 命名卷 `cover-cache` 持久化；HLS/CMAF 正式资产使用 `BOBO_HLS_HOST_PATH` 指向的宿主机目录。`docker compose down --volumes` 只会删除自动封面缓存，不会删除正式资产 bind mount。

Compose 为本项目的默认 bridge 网络固定使用 `1400` MTU，用于兼容部分服务器经 Docker NAT 访问百度 HTTPS 时的 TLS 握手分片问题；该设置仅作用于本项目网络，不修改 Docker 全局网络配置。

## Android 调试

Android 模拟器访问本机服务：

```powershell
cd Client
C:\Users\yxb\fvm\default\bin\flutter.bat run --dart-define=API_BASE_URL=http://10.0.2.2:5171
```

真机调试时，把地址改成电脑在同一局域网中的 IP，例如：

```powershell
C:\Users\yxb\fvm\default\bin\flutter.bat run --dart-define=API_BASE_URL=http://192.168.1.20:5171
```

Android Debug 允许局域网 HTTP；Release 部署应通过 HTTPS 访问。

## Android 静默升级

Android 应用会在启动和从后台恢复时检查 `GET /api/v1/app-updates/latest`。发现更高的 `versionCode` 后，交给 Android 系统下载服务在后台下载；应用进程退出、网络切换或系统重启后仍可恢复任务。下载完成后会依次校验文件长度、SHA-256、应用包名、构建号和签名，全部通过才显示“新版本已经准备好”弹窗。

Web Client 同时提供公开的 `/download/` 页面，无需登录即可读取最新升级清单、查看更新说明并下载当前 APK。页面只接受 Service 生成的同源 `/api/v1/app-updates/packages/*.apk` 地址；本地 Client 默认可通过 <http://localhost:5170/download/> 访问，正式地址随站点域名保持一致。

发布新版本时，先提升 `Client/pubspec.yaml` 的 `version`，然后在仓库根目录执行：

```powershell
.\scripts\publish-android-update.ps1 `
  -ReleaseNote @('新增静默升级', '优化播放稳定性')
```

脚本默认把 `https://wx.jiayuntong.com:5172/server/` 写入 APK；本地联调仍可通过 `-ApiBaseUrl` 覆盖。脚本会构建 Android Release APK，将版本化安装包写入 `Service/updates`，计算 SHA-256，并最后原子替换 `latest.json`。升级目录使用 bind mount，发布新包不需要重建 Service 镜像；接口确认命令：

```powershell
Invoke-RestMethod http://localhost:5171/api/v1/app-updates/latest
Invoke-RestMethod https://wx.jiayuntong.com:5172/server/api/v1/app-updates/latest
```

本地 HTTP 验收必须显式添加 `-AllowInsecureHttp`；正式发布只允许 HTTPS。普通 Android 应用不能绕过系统安装确认：首次点击“重启并安装”时，Android 8 及以上可能要求开启“允许来自此来源的应用”，返回后会继续打开系统安装器。

当前项目的 Release 构建仍使用调试签名，只适合本机链路验收。同一设备上的升级包必须与已安装版本使用完全相同的签名；正式投放前必须改用受保护的固定发布密钥并妥善备份，否则无法覆盖升级。

已发布的版本号对应的 APK 不允许被不同内容覆盖；发布脚本发现同版本产物哈希变化时会终止，并要求先提升 `Client/pubspec.yaml` 的版本号，避免客户端缓存旧包。

## 本地开发

先安装 FFmpeg 并确保 `ffmpeg` 位于 `PATH`。Flutter Web 与 Rust Service 本地开发时分别启动：

```powershell
cd Client
C:\Users\yxb\fvm\default\bin\flutter.bat pub get
C:\Users\yxb\fvm\default\bin\flutter.bat run -d chrome --web-port 5170 --dart-define=API_BASE_URL=http://localhost:5171

cd ..\Service
$env:BOBO_BIND='0.0.0.0:5171'
$env:BOBO_INITIAL_USERNAME='yxb'
$env:BOBO_INITIAL_PASSWORD='请设置本地测试密码'
cargo run
```

Service 容器内部默认监听 `0.0.0.0:8080`，本地数据库为 `Service/data/bobo.db`，本地媒体目录为 `Service/media`，自动封面缓存为 `Service/cover-cache`，HLS/CMAF 缓存为 `Service/hls-cache`，升级包目录为 `Service/updates`。可通过 `BOBO_BIND`、`BOBO_DATABASE_PATH`、`BOBO_INITIAL_USERNAME`、`BOBO_INITIAL_PASSWORD`、`BOBO_SESSION_DAYS`、`BOBO_CORS_ORIGINS`、`BOBO_MEDIA_DIR`、`BOBO_COVER_CACHE_DIR`、`BOBO_HLS_CACHE_DIR`、`BOBO_HLS_PREWARM_LIMIT`、`BOBO_UPDATE_DIR`、`BOBO_DEFAULT_COVER_PATH`、`BOBO_FFMPEG_BIN`、`BOBO_COVER_CAPTURE_SECS`、`BOBO_SCAN_DEBOUNCE_MS` 和 `BOBO_SCAN_INTERVAL_SECS` 覆盖。

## 验收命令

```powershell
cd Service
cargo fmt --check
cargo clippy --all-targets --all-features -- -D warnings
cargo test

cd ..\Client
C:\Users\yxb\fvm\default\bin\flutter.bat analyze
C:\Users\yxb\fvm\default\bin\flutter.bat test
cd ..
.\scripts\build-web-release.ps1
cd Client
C:\Users\yxb\fvm\default\bin\flutter.bat build apk --debug

cd ..
docker compose config
docker compose build
docker compose up -d
docker compose exec service ffmpeg -version
```

`build-web-release.ps1` 默认使用 WebAssembly 构建并保留 JavaScript 回退，会为本次 Web 构建生成统一的 14 位时间戳：启动入口使用 `flutter_bootstrap.js?v=时间戳`，Wasm、支持运行时与回退主程序分别重命名为 `main.时间戳.dart.wasm`、`main.时间戳.dart.mjs` 和 `main.时间戳.dart.js`，同时清理 Flutter Service Worker 中可能存在的固定名引用。Flutter 的字体、资源清单、图片与着色器同步复制到 `build-assets/时间戳/assets/`，启动配置通过 `assetBase` 指向该版本目录，避免新主程序复用旧图标字体子集；原 `assets/` 保留供独立下载页使用。这样每次发布的主程序和静态资源 URL 都独立，浏览器不会误用上一个版本。CanvasKit、skwasm 等 Flutter 渲染资源随站点同源发布，不依赖国内网络不稳定的 `www.gstatic.com`。Client Nginx 为 Flutter 页面发送 COOP/COEP 响应头，并分别以 `application/wasm` 和 `application/javascript` 提供 `.wasm`、`.mjs` 文件，使支持 WasmGC 的 Chromium 浏览器启用 skwasm 多线程渲染；不支持的浏览器自动使用 JavaScript/CanvasKit 回退。Docker 镜像构建也会执行同一套版本化逻辑；如需可复现构建，可通过 `WEB_BUILD_TIMESTAMP` 构建参数显式指定时间戳。

接口快速检查：

```powershell
Invoke-RestMethod http://localhost:5170/healthz
Invoke-RestMethod http://localhost:5171/healthz
Invoke-WebRequest http://localhost:5171/api/v1/app-updates/latest -SkipHttpErrorCheck

$webSession = New-Object Microsoft.PowerShell.Commands.WebRequestSession
$loginBody = @{ username = 'yxb'; password = '请填写测试密码' } | ConvertTo-Json
Invoke-RestMethod http://localhost:5171/api/v1/auth/login `
  -Method Post -ContentType 'application/json' -Body $loginBody -WebSession $webSession
Invoke-RestMethod http://localhost:5171/api/v1/videos -WebSession $webSession
Invoke-RestMethod http://localhost:5171/api/v1/cloud/videos -WebSession $webSession
Invoke-RestMethod http://localhost:5171/api/v1/cloud/photos -WebSession $webSession
```

完整产品范围、接口契约和验收标准见 [需求说明.md](需求说明.md)。
