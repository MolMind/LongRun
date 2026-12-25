# LongRun Relay 的 NAS 部署

[状态页](https://api.gameghostgo.com/LongRun/) 与 `wss://api.gameghostgo.com/LongRun/v1/ws` 共用公网入口。Caddy 只把 `/LongRun/`、健康检查、注册、邀请和 WebSocket 转给 Relay。其他路径返回 404。手机使用系统信任的 HTTPS 和 WSS。

## 网关首次接入

NAS 使用已有的 TLS 转发、共享 Caddy 和 `idealoom_default` 网络。网关的 Caddyfile 末尾需有独立的 `import /etc/caddy/sites.d/*.caddy`。在网关的 Compose 目录中把 `compose.ingress.yaml` 合并到 NAS 本机的 `compose.override.yaml`，保留现有挂载。代理只读挂载证书目录和 `/opt/IdeaLoom/LongRun/ingress`。检查证书路径、网络和 `docker compose config --quiet` 后，仅首次应用挂载时需要更新 proxy 容器。

`longrun.caddy` 是 LongRun 的独立站点。不要在其他项目中复制路由或私钥。`longrun.inc` 供已有的 IdeaLoom Nginx 入口使用，发布脚本不改动 Nginx 或其他项目的 Compose 文件。

## 更新

在有 NAS SSH 权限的 Mac 上，从仓库根目录运行以下命令。

```sh
python3 -m unittest discover -s services/relay/tests -v
Scripts/deploy-nas-relay.sh
```

脚本只上传明确列出的文件。在 `/opt/IdeaLoom/LongRun/services/relay` 保留原令牌和数据库，更新公网地址并只重建 Relay。仅在站点配置变化时校验并平滑重载 Caddy。发布前的文件和镜像标签保存在 NAS 的私有 `.releases/relay.*/previous` 目录及 Docker 本机镜像库，NAS 健康检查失败会尝试回退。不要公开备份。

`.env` 权限为 `0600`，首次部署自动生成注册令牌。`data/` 归 UID/GID `1000:10`，权限为 `0700`。`LONGRUN_RELAY_ALLOW_INSECURE=1` 仅用于 Docker 网络内的 8765、8766，两个端口均不映射到公网。首次生成二维码时 Mac 从环境、钥匙串或已授权的 SSH 别名 `Nas` 读取令牌。令牌不能放进二维码、iOS 应用或仓库。

## 公网验收

```sh
curl -fsS https://api.gameghostgo.com/LongRun/readyz
curl -fsS https://api.gameghostgo.com/LongRun/
```

应显示 `"ok":true` 和当前 WSS 地址。状态页只验证路由，配对还需完成签名握手、扫描、Mac 批准、快照同步和解除配对。
