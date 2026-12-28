# LongRun Relay

这是 LongRun 跨设备版本的正式 Relay 服务。Relay 保存租约、设备公钥、邀请和有限的操作收据，启用皮肤服务时还会保存皮肤素材与发布记录，不保存 Codex 凭据，也不持久化完整会话正文。

## 本地运行

```bash
cd services/relay
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt
LONGRUN_RELAY_BOOTSTRAP_TOKEN=dev-token .venv/bin/python server.py \
  --host 127.0.0.1 --port 8765 --health-port 8766 --db /tmp/longrun-relay.sqlite3
```

开发环境可以使用 `ws://127.0.0.1:8765/v1/ws`。真机和线上配置必须使用系统信任链上的 `wss://`，服务会拒绝没有 TLS 的公网部署。

## 注册 Mac

Mac 配对服务使用仅限 Mac 的 bootstrap token 调用 `POST /v1/hosts/register`，然后通过 WSS 保持主机控制连接。邀请是一次性的，默认 5 分钟过期。Relay 不会替 Mac 批准权限，也不会把离线写操作排队。

LongRun 启动的隔离主机会响应 `sync.request`，回传有主机签名的有限会话快照。写操作帧会经过权限校验并交给 Mac 回调，服务不会替 Codex 执行任何动作。

线上部署需要反向代理提供 TLS，代理只转发 `/v1/ws` 和 `/v1/*`，并设置 `LONGRUN_RELAY_PUBLIC_URL=wss://relay.example.com/v1/ws`。生产数据库应放在持久磁盘，`LONGRUN_RELAY_BOOTSTRAP_TOKEN` 使用密钥管理服务注入。

仓库附带 `docker-compose.yml` 和 Caddy 配置。设置 `LONGRUN_RELAY_DOMAIN` 后可以用它作为 TLS 终止层，Relay 容器本身仍只监听内部网络。

```bash
LONGRUN_RELAY_BOOTSTRAP_TOKEN='change-me' \
LONGRUN_RELAY_PUBLIC_URL='wss://relay.example.com/v1/ws' \
python3 server.py --host 127.0.0.1 --port 8765 --health-port 8766 --db /var/lib/longrun/relay.sqlite3
```

`GET /healthz` 和 `GET /readyz` 返回 JSON。`POST /v1/invites` 只接受已经注册的 Mac 公钥，不能用来绕过设备认证。

## 线上配置

对外提供 HTTPS 和 WSS 服务，使用自有域名与证书。Mac 和 iPhone 应配置相同的 Relay 地址，注册令牌仅在受信任环境中提供。

## 启动皮肤和管理后台

安装上面的 Python 依赖后，在仓库根目录运行以下命令。

```sh
services/relay/.venv/bin/python Scripts/skin-demo.py
```

演示会启动本机临时 Relay 和 `swift run LongRun --demo`，终端显示后台地址和一次性演示环境的管理令牌。在 LongRun 进入「启动皮肤」，选择一张卡片下载安装，再预览、调整参数和应用。演示退出后会清理临时目录。演示公钥只对连接 127.0.0.1 的演示客户端生效。常规应用只信任源码内的公钥。

### 发布流程

后台支持按状态筛选、搜索、修改已有皮肤、新建皮肤、保存草稿、发布、下架和重新发布旧版。保存草稿不会改变线上版本。回退会把选中的内容复制为更高版本，已有用户也可以更新。下架后已安装用户仍可离线使用。提交时发现其他管理员已修改版本，请刷新页面重新编辑。

同一个 ID 始终使用同一套渲染模板，ID 以英文字母开头，最多 48 个字符，可以包含数字、下划线和短横线。换图时按模板槽位提供 8 位非交错 RGB 或 RGBA PNG，建议沿用原图的比例和主体位置。单图最大 4096 × 4096 且不超过 8388608 像素，封面不超过 2 MiB，其余每张不超过 12 MiB。复用模板可以直接发布，增加新动效、着色器或模板内的固定文案需要更新客户端。正式启用前请确认首批素材的分发授权。

### 线上设置

- 服务端启动时读取 `LONGRUN_SKIN_KEY`，值为 Base64 编码的 Ed25519 32 字节原始私钥，与 `SkinLibrary.swift` 中的公钥配对。未设置时关闭整个皮肤接口。备份私钥并通过服务端密钥配置注入。更换密钥前需规划旧客户端和离线目录的信任迁移。
- `LONGRUN_SKIN_ADMIN` 为独立高强度随机令牌，未设置时禁用管理操作。请通过 HTTPS 访问后台，令牌只在页面内存中使用。不要复用 Relay 配对令牌。
- 容器的 `LONGRUN_SKIN_DIR` 默认为 `/data/skins`，持久保存版本记录和按 SHA-256 命名的图片。首次启用导入并上架八款皮肤，后续启动保留后台操作。使用单个 Relay 实例写入此目录。历史版本和未引用的上传会保留，应监控磁盘并整体备份。
- 客户端目录根地址示例为 `https://relay.example.invalid/LongRun/v1/skins`，可使用 `LONGRUN_SKIN_URL` 指定同一签名方的其他服务。管理页位于根地址下的 `/admin`。公开接口为 `GET /catalog` 和 `GET /files/{sha256}`，管理接口为 `GET/POST /manage` 和 `POST /upload`。客户端校验目录签名、文件大小、摘要、类型和像素限制后再切换本地版本。
- Mac 端将已安装资源保存在 `~/Library/Application Support/LongRun/Skins`。旧版内置皮肤不会自动下载。升级后需重新选择、下载和应用，原有播放速度和欢迎语设置会保留。

在仓库根目录执行联调检查，使用临时密钥和临时目录。

```sh
services/relay/.venv/bin/python -m unittest discover -s services/relay/tests
services/relay/.venv/bin/python Scripts/skin-demo.py --check
Scripts/verify.sh
```
