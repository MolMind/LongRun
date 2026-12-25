# LongRun Relay

这是 LongRun 跨设备版本的正式 Relay 服务。Relay 只保存租约、设备公钥、邀请和有限的操作收据，不保存 Codex 凭据，也不持久化完整会话正文。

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
