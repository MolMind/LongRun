# LongRun Relay

[文档首页](../../docs/README.md) · [连接 iPhone](../../docs/guide/iphone.md) · [跨端协议](../../apps/mobile/ios/WIRE.md) · [联调验证](../../docs/development/verification.md)

这是 LongRun 跨设备版本的正式 Relay 服务。Relay 保存租约、设备公钥、邀请和有限的操作收据，启用皮肤服务时还会保存皮肤素材与发布记录，不保存 Codex 凭据，也不持久化完整会话正文。

## 本地运行

```bash
cd services/relay
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt
LONGRUN_RELAY_BOOTSTRAP_TOKEN="$(openssl rand -hex 32)" .venv/bin/python server.py \
  --host 127.0.0.1 --port 8765 --health-port 8766 --db /tmp/longrun-relay.sqlite3
```

开发环境可以使用 `ws://127.0.0.1:8765/v1/ws`。真机和线上配置必须使用系统信任链上的 `wss://`，服务会拒绝没有 TLS 的公网部署。

## 注册 Mac

Mac 配对服务使用仅限 Mac 的 bootstrap token 调用 `POST /v1/hosts/register`，然后通过 WSS 保持主机控制连接。邀请是一次性的，默认 5 分钟过期。Relay 不会替 Mac 批准权限，也不会把离线写操作排队。

LongRun 启动的隔离主机会响应 `sync.request`，回传有主机签名的有限会话快照。写操作帧会经过权限校验并交给 Mac 回调，服务不会替 Codex 执行任何动作。

线上部署需要反向代理提供 TLS，代理只转发 `/v1/ws` 和 `/v1/*`，并设置 `LONGRUN_RELAY_PUBLIC_URL=wss://relay.example.com/v1/ws`。生产数据库应放在持久磁盘，`LONGRUN_RELAY_BOOTSTRAP_TOKEN` 使用密钥管理服务注入。

仓库附带 `docker-compose.yml` 和 Caddy 配置。设置 `LONGRUN_RELAY_DOMAIN` 后可以用它作为 TLS 终止层，Relay 容器本身仍只监听内部网络。

```bash
: "${LONGRUN_RELAY_BOOTSTRAP_TOKEN:?请先通过密钥管理服务配置注册令牌}"
export LONGRUN_RELAY_BOOTSTRAP_TOKEN
LONGRUN_RELAY_PUBLIC_URL='wss://relay.example.com/v1/ws' \
python3 server.py --host 127.0.0.1 --port 8765 --health-port 8766 --db /var/lib/longrun/relay.sqlite3
```

`GET /healthz` 和 `GET /readyz` 返回 JSON。`POST /v1/invites` 只接受已经注册的 Mac 公钥，不能用来绕过设备认证。

## 服务器部署

准备一个指向服务器的域名、可用的 80 和 443 端口，以及 Docker Compose。以下命令在仓库根目录开始执行。

```sh
cd services/relay
umask 077
cp -n .env.example .env
```

在服务器的私有环境文件 `.env` 中设置实际域名、HTTPS 地址和 WSS 地址。为 `LONGRUN_RELAY_BOOTSTRAP_TOKEN` 填入独立的随机值，可在服务器上运行 `openssl rand -hex 32` 生成。按需配置下文的皮肤签名和管理令牌。不要提交环境文件。皮肤签名私钥与后台管理令牌仅配置在服务器。

```sh
docker compose config --quiet
docker compose up -d --build
curl -fsS https://relay.example.com/readyz
```

将示例域名替换为自己的域名。Caddy 负责 HTTPS 和 WSS，Relay 两个内部端口只在容器网络开放。已有网关可参照 [Caddyfile](Caddyfile) 配置路由。升级前备份环境文件和数据卷，保留数据库、皮肤目录与签名密钥，避免删除数据卷。

Mac 配对客户端从启动环境读取以下变量。请通过本机私有配置注入，勿将注册令牌分发给未获授权的设备。

| 变量 | 取值 |
| --- | --- |
| `LONGRUN_RELAY_URL` | `wss://relay.example.com/v1/ws` |
| `LONGRUN_RELAY_API_URL` | `https://relay.example.com` |
| `LONGRUN_RELAY_TENANT` | 自定义租户名 |
| `LONGRUN_RELAY_TOKEN` | 对应服务端的 `LONGRUN_RELAY_BOOTSTRAP_TOKEN` |

## 客户端服务地址

公开源码不包含正式服务地址。未配置时，Mac 不自动连接更新、皮肤或统计服务，已安装的本地皮肤仍可使用。iPhone 不会自动信任扫码获得的任意管理地址。

在仓库根目录新建 Git 忽略的 `private/ops/client-services.xcconfig`，用自己的域名替换示例。若服务位于根路径，省略第二行。

```xcconfig
LONGRUN_SERVICE_HOST = relay.example.com
LONGRUN_SERVICE_PREFIX = /LongRun
```

- Mac 打包和 iPhone 编译时读取此配置。客户端会包含连接所需的公开地址。这里只填写主机、可选端口和路径前缀。禁止写入令牌、账号、SSH 配置或私钥。
- 皮肤目录、更新和设备连接分别使用前缀下的 `/v1/skins`、`/updates/` 和 `/v1/ws`。发布脚本从同一配置读取服务地址，未配置时不会发送管理凭据。
- Mac 配对使用上表的独立启动配置。仅在原部署需要沿用旧钥匙串授权时，可在配置文件里加 `LONGRUN_LEGACY_RELAY_TENANT` 指定原租户。更换服务器时移除此项，给新服务器单独配置凭据。iPhone 需要重新构建才能信任新的管理地址。

## 使用统计

启用皮肤目录与管理后台后，在 `https://relay.example.com/v1/skins/admin` 登录，打开「数据统计」。[接入官网下载](../../website/README.md#下载统计)后，下载和安装分别计数。旧版本和接入前的历史记录无法回填。

| 指标 | 计次条件 | 去重口径 |
| --- | --- | --- |
| 官网下载 | 官网服务完整发送一份 DMG。同一浏览器在 24 小时内的断点续传合并计算。HEAD、预取、GitHub 和应用内更新不计入 | 同一浏览器的随机 Cookie |
| 官网安装 | 应用复制到系统或用户的「应用程序」后首次启动并上报，且 macOS 提供的来源匹配官网 | 同一本机用户的随机客户端编号 |
| 全部来源安装 | 官网、其他渠道和来源不明的安装。重开同一份应用不增加次数，重新安装后首次启动可再次计数 | 跨来源按客户端编号去重 |

官网使用仅限本网站的 `LongRunDownload` Cookie，有效期 90 天。收到 DNT 或 GPC 拒绝信号时不设置 Cookie，也不记录下载。浏览器更换、清除或拒收 Cookie 会影响去重。下载完成无法证明安装成功。浏览器与客户端使用互不关联的编号，两者的去重数都只能用于观察趋势。

Mac 端默认开启，可在「启动皮肤 → 使用统计」关闭。设置按服务器地址独立保存。关闭后取消请求、清除客户端随机编号和待发记录，不补报关闭期间的安装。演示、界面快照和常规自检不上传。关闭不影响下载或离线播放。

客户端向皮肤服务的 `POST /events` 发送事件名和应用版本。启动及皮肤操作只累计次数，皮肤事件另含皮肤 ID 和版本。播放次数代表开始播放。安装事件另含来源类别、最长使用 90 天的随机客户端编号和防止重试重复计数的一次性编号。应用只在本机判断下载来源。来源信息缺失时归入「来源不明」，新版内置更新器完成的自动更新不计为安装。

统计库 `metrics.sqlite3` 仅保存随机编号的分域摘要、计数所需字段和临时续传范围，不记录 IP、浏览器特征、硬件编号、账号、任务、路径、对话或欢迎语。服务按 UTC 日期保留最近 90 天，读写时清理过期记录。代理层的访问日志需独立配置保留规则。

后台通过受管理令牌保护的 `GET /metrics` 获取汇总。可按日期、事件、客户端版本筛选，查看皮肤排行、每日明细，导出 CSV。区间总计对所选日期和版本统一去重，不能累加每日去重数。建议在网关限制公开上报接口的请求频率。

## 启动皮肤和管理后台

安装上面的 Python 依赖后，在仓库根目录运行以下命令。

```sh
services/relay/.venv/bin/python Scripts/skin-demo.py
```

演示会启动本机临时 Relay 和 `swift run LongRun --demo`，终端显示后台地址和临时管理令牌文件的位置，文件仅当前用户可读写。在 LongRun 进入「启动皮肤」，选择一张卡片下载安装，再预览、调整参数和应用。演示退出后会清理临时目录。演示公钥只对连接 127.0.0.1 的演示客户端生效。常规应用只信任源码内的公钥。

### 发布流程

后台支持按状态筛选、搜索、修改已有皮肤、新建皮肤、保存草稿、发布、下架和重新发布旧版。保存草稿不会改变线上版本。回退会把选中的内容复制为更高版本，已有用户也可以更新。下架后已安装用户仍可离线使用。提交时发现其他管理员已修改版本，请刷新页面重新编辑。

同一个 ID 始终使用同一套渲染模板，ID 以英文字母开头，最多 48 个字符，可以包含数字、下划线和短横线。换图时按模板槽位提供 8 位非交错 RGB 或 RGBA PNG，建议沿用原图的比例和主体位置。单图最大 4096 × 4096 且不超过 8388608 像素，封面不超过 2 MiB，其余每张不超过 12 MiB。复用模板可以直接发布，增加新动效、着色器或模板内的固定文案需要更新客户端。正式启用前请确认首批素材的分发授权。

从 LongRun 0.2.57 起，选择 `Video` 模板可直接发布成片。上传一张 16∶9 的 PNG 封面和一段单轨、无音轨的 H.264 MP4，时长 1–12 秒，视频不超过 12 MiB，分辨率限制与图片相同。后台从文件读取时长，客户端按实际倍速显示。列表只请求封面，用户点击「下载安装」后才下载视频并校验解码。旧版客户端会跳过视频模板。

已有目录升级后，可按需新建「叩」(`Kon`)、「支配号外」(`Makima`) 和「花与瞳」(`Blossom`)。封面和视频对应 `skins/<ID>Cover.png` 和 `skins/<ID>.mp4`。保留原目录和已发布版本，逐项保存草稿、核对后上架。

### 线上设置

- 服务端启动时读取 `LONGRUN_SKIN_KEY`，值为 Base64 编码的 Ed25519 32 字节原始私钥，与 `SkinLibrary.swift` 中的公钥配对。未设置时关闭整个皮肤接口。备份私钥并通过服务端密钥配置注入。更换密钥前需规划旧客户端和离线目录的信任迁移。
- `LONGRUN_SKIN_ADMIN` 为独立高强度随机令牌，未设置时禁用管理操作。请通过 HTTPS 访问后台，令牌只在页面内存中使用。不要复用 Relay 配对令牌。
- 容器的 `LONGRUN_SKIN_DIR` 默认为 `/data/skins`，持久保存版本记录和按 SHA-256 命名的图片与视频。首次启用导入并上架十二款皮肤，后续启动保留后台操作。使用单个 Relay 实例写入此目录。历史版本和未引用的上传会保留，应监控磁盘并整体备份。
- 皮肤服务使用上面的客户端服务地址。开发时可用 `LONGRUN_SKIN_URL=https://relay.example.com/v1/skins` 指定地址，并使用自己的签名公钥构建客户端。管理页位于根地址下的 `/admin`。公开接口为 `GET /catalog` 和 `GET /files/{sha256}`，管理接口为 `GET/POST /manage` 和 `POST /upload`。客户端校验目录签名、文件大小、摘要、类型和像素限制后再切换本地版本。
- Mac 端将已安装资源保存在 `~/Library/Application Support/LongRun/Skins`。旧版内置皮肤不会自动下载。升级后需重新选择、下载和应用，原有播放速度和欢迎语设置会保留。

在仓库根目录执行联调检查，使用临时密钥和临时目录。

```sh
services/relay/.venv/bin/python -m unittest discover -s services/relay/tests
services/relay/.venv/bin/python Scripts/skin-demo.py --check
Scripts/verify.sh
```

## 版本管理与 Agent 接口

登录管理后台，选择「版本管理」即可上传 DMG、修改最低支持构建号、切换强制更新、取消待发布任务或查看历史。签名在发布 Mac 上自动完成。部署与命令见[版本与皮肤发布](../../docs/guide/mac-updates.md)。

Agent 使用独立 Bearer 令牌。版本权限可访问 `GET /v1/skins/releases`、`POST /v1/skins/releases/upload`（原始 DMG）、`POST /v1/skins/releases`（JSON，action 为 release、policy 或 cancel）。皮肤权限可调用 manage、upload 和素材预览。两者均无数据统计权限。发布队列以 base 校验线上 revision、新包以 sha256 锁定已上传内容，取消任务还要匹配 pending.revision。状态冲突返回 409。
