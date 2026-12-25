# LongRun 官网

这里是 LongRun 的静态产品官网。页面使用原生 HTML、CSS 和少量 JavaScript，不需要 Node.js 或第三方构建工具。

## 本机预览

在 LongRun 仓库根目录启动静态服务器。

```sh
python3 -m http.server 4173
```

然后打开 [http://127.0.0.1:4173/website/](http://127.0.0.1:4173/website/)。首页下载按钮指向发布目录中的最新 DMG，发布目录同时提供 SHA-256 校验文件。

首页包含 Mac 与 iPhone 预览切换、自动播放的界面截图、动态进度条和轻量背景粒子。平台区展示 Mac、iPhone、Android 与 Windows 的当前入口状态。英文页面位于 [en.html](en.html)。

## 发布

部署时将 `website/` 作为站点目录，并将最新版安装包放到发布环境配置的下载地址。当前页面是可直接部署的静态产品介绍，不包含账号登录、支付和远程控制。
