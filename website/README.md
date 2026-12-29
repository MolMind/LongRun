# LongRun 官网

这里是 LongRun 的静态产品官网。页面使用原生 HTML、CSS 和少量 JavaScript，不需要 Node.js 或第三方构建工具。

## 本机预览

在 LongRun 仓库根目录启动静态服务器。

```sh
python3 -m http.server 4173
```

然后打开 [http://127.0.0.1:4173/website/](http://127.0.0.1:4173/website/)。首页下载按钮指向发布目录中的最新 DMG，发布目录同时提供 SHA-256 校验文件。

首页包含 Mac 与 iPhone 预览切换、自动播放的界面截图、动态进度条和轻量背景粒子。平台区展示 Mac、iPhone、Android 与 Windows 的当前入口状态。[首页](index.html) 默认展示英文，[中文页面](zh.html) 可从右上角进入。旧的 [en.html](en.html) 地址会转到英文首页。

## 发布

部署时将 `website/` 作为站点目录。将 `dist/` 中通过 Release 验证的 DMG 复制到站点根目录，在 `SHA256SUMS` 追加校验值，并同步更新中英文页面的版本号、下载地址和 GitHub Release 链接。当前页面是可直接部署的静态产品介绍，不包含账号登录、支付和远程控制。

## 下载统计

纯静态部署仍能下载，但不会产生统计。要统计下载次数和去重浏览器数，请先启用 [Relay 皮肤目录与管理后台](../services/relay/README.md#使用统计)，再接入中英文按钮和直链共用的 DMG 路径。无需在页面添加跟踪脚本。

**已有官网网关**　将官网发布目录只读挂载至 Relay，设置 `LONGRUN_DOWNLOAD_DIR` 为容器内的绝对路径。仅将匹配 `^/LongRun/LongRun-[0-9]+[.][0-9]+[.][0-9]+[.]dmg$` 的请求转发给内网 HTTP 端口 8766。保留原始路径、Range、Cookie、DNT、Sec-GPC 和 Set-Cookie，跳过 CDN 缓存。保持其他静态内容和应用内更新的原有路由。可参考 [Caddy 配置](../services/relay/website.caddy)，统计服务不可用时由网关从原目录继续提供下载。

**使用配套 Caddy 托管官网**　在 `services/relay/.env` 中设置独立的 `LONGRUN_WEBSITE_DOMAIN` 以及只含公开文件的 `LONGRUN_WEBSITE_DIR`。两个域名均需指向 Caddy，生产环境使用 HTTPS。启动时加载官网配置。

```sh
cd services/relay
docker compose -f docker-compose.yml -f compose.website.yml config --quiet
docker compose -f docker-compose.yml -f compose.website.yml up -d --build
```

在同一浏览器从中英文页面各下载一次完整安装包，在「管理后台 → 数据统计」刷新，官网下载应增加两次，同一浏览器在所选区间内只计一次。安装要求启用统计的新版客户端首次运行，macOS 未保留来源时在「来源不明安装」中展示。详见[统计口径与保留时间](../services/relay/README.md#使用统计)。
