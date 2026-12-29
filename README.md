<div align="center">
  <img src="website/assets/longrun-mark.svg" width="78" alt="LongRun">
  <h1>LongRun</h1>
  <p><strong>让长任务，安静地跑下去。</strong></p>
  <p>
    <a href="https://molmind.cn/LongRun/">官网</a> ·
    <a href="docs/README.md">文档</a> ·
    <a href="README.en.md">English</a> ·
    <a href="https://github.com/MolMind/LongRun">GitHub</a>
  </p>
</div>

LongRun 是原生 macOS 菜单栏工具，用来管理 Codex 账号、资源池和长任务。它在授权范围内监控额度，满足条件时尝试在原会话接续任务。你可以继续使用原生 Codex 窗口，也可以在配对的 iPhone 上处理 Mac 提供的操作。

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="website/assets/overview.png">
  <img src="website/assets/longrun-flow.gif" width="100%" alt="LongRun 动态宣传图，依次展示守护概览、账号额度、菜单栏浮窗、手机连接和手机额度">
</picture>

<p align="center"><a href="website/assets/longrun-flow.mp4">观看高清宣传片（MP4）</a></p>

## 快速开始

1. 从[官网](https://molmind.cn/LongRun/zh.html)下载并安装 LongRun。需要 macOS 14 或更高版本。
2. 在「账号」关联本机登录查看额度，或完成网页授权。在「资源池」新建池并拖入账号。
3. 在「守护」点「添加守护 Codex」，选择窗口和池。主窗口可先监控额度，点「启用续跑」会重开窗口。

手动换号不会发送消息。切换主窗口会影响共用默认登录的 Codex CLI，请先保存草稿。启用续跑后，剩余额度 ≤ 10% 时预查备用账号，≤ 2% 时再次核对原回合和队列。结果不确定时请先核对原会话。

[Mac 使用与排查](docs/guide/macos.md) · [连接 iPhone](docs/guide/iphone.md) · [守护与会话恢复](docs/development/guard.md)

## [Codex 启动皮肤](https://molmind.cn/LongRun/zh.html#skins)

在 LongRun 的「启动皮肤」里选一款喜欢的动画，按需下载，预览并调整播放速度，再点「一键应用」。保持 LongRun 运行，下次启动 Codex 就能看到。已安装的皮肤可离线播放，点击画面即可跳过。

匿名使用统计默认开启，可在「启动皮肤 → 使用统计」随时关闭。仅分享启动和皮肤操作次数及相关版本信息，不上传账号、设备标识或对话。

## 开发与贡献

从仓库根目录运行 `swift run LongRun --demo` 体验演示，执行 `Scripts/verify.sh` 做常规验证。仓库包含 macOS 与 iPhone 客户端、Relay 服务和静态官网。项目使用 [Apache-2.0](LICENSE) 许可证。

[文档目录](docs/README.md) · [源码导航](docs/project-brief.md) · [测试与打包](docs/development/verification.md) · [服务器部署与皮肤管理](services/relay/README.md#服务器部署)

欢迎提交 Issue 和 Pull Request。涉及真实账号或工作区时请先确认授权范围，公开前移除账号标识、令牌、二维码、机器路径和原始日志。

---

LongRun 由 [MolMind](https://github.com/MolMind) 制作。Codex、OpenAI 及其他产品名称和标志归各自权利人所有。
