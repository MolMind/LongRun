<p align="center">
  <img src="docs/assets/readme/longrun-zh.webp" width="100%" alt="LongRun · 让长任务，安静地跑下去。Mac 上的 Codex 守护面板与 iPhone 上的资源池">
</p>

<p align="center">
  <a href="https://molmind.cn/LongRun/zh.html"><strong>下载</strong></a> ·
  <a href="docs/README.md">文档</a> ·
  <a href="#codex-启动皮肤">启动皮肤</a> ·
  <a href="#参与-longrun">参与</a> ·
  <a href="README.en.md">English</a>
</p>

**LongRun** 是一款 Harness 辅助应用，帮你守护 Codex 长任务。你可以照常在 Codex 里工作，随时在 LongRun 查看会话状态、运行时长和剩余额度。

- 按项目把账号分到不同的**资源池**，分别查看 5 小时和每周额度。池内平均值只计算有效读数，已用尽的账号按 0% 计入。
- 启用**自动续跑**后，LongRun 会在额度将尽时检查同池备用账号，通过核验后尝试换号，在原会话继续任务。
- [配对 iPhone](docs/guide/iphone.md) 后，离开电脑也能查看额度、回答问题、处理审批。任务仍在 Mac 上运行。

### 快速开始

[下载 Mac 版](https://molmind.cn/LongRun/zh.html)，打开 DMG，将 LongRun 拖入「应用程序」。需要 macOS 14 或更高版本。

1. 在「**账号**」里关联本机登录，即可查看额度。需要独立窗口或自动续跑时，请先完成网页授权。
2. 在「**资源池**」按 `⌘N` 新建一个池，把当前账号和备用账号拖进去。
3. 在「**守护**」点击「添加守护 Codex」，选择窗口和资源池。主窗口可以先只监控额度，准备好后再点「启用续跑」。

> 在主窗口启用续跑或切换账号会重开窗口，请先保存草稿。手动换号不会发送新消息。切换主窗口账号还会影响共用默认登录的 Codex CLI。

<details>
<summary>什么时候会自动换号？</summary>

启用续跑后，LongRun 根据当前账号的剩余额度判断是否换号。资源池平均值只供查看。

- **剩余 ≤ 10%** 时，提前检查同池有没有可用的备用账号。
- **剩余 ≤ 2%** 时，再次核对账号、模型、正在运行的回合和输入队列。条件满足后才尝试换号，在原会话接续。
- 遇到待审批、待回答或排队中的输入，LongRun 会暂停切换。若结果不确定，请先回到原会话核对，避免重复发送。

详见[守护与会话恢复](docs/development/guard.md)。

</details>

[演示视频](website/assets/longrun-flow.mp4) · [Mac 指南](docs/guide/macos.md) · [iPhone 安装](apps/mobile/ios/README.md)

### Codex 启动皮肤

给 Codex 换个开场。下面是四款皮肤的实际启动动画片段。

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/assets/readme/starfall-still.webp">
    <img src="docs/assets/readme/starfall.webp" alt="星光勾勒出龙角和长发，角色睁眼后露出笑容">
  </picture>
  <br><sup>星芒觉醒 2.0</sup>
</p>

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/assets/readme/bug-stop-still.webp">
    <img src="docs/assets/readme/bug-stop.webp" alt="女孩合上书，举起写着叉号的红色警示牌">
  </picture>
  <br><sup>Bug 止步</sup>
</p>

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/assets/readme/makima-still.webp">
    <img src="docs/assets/readme/makima.webp" alt="红黑报纸版面滚动，玛奇玛向前伸手，左侧出现 Codex 和「支配号外」标题">
  </picture>
  <br><sup>支配号外</sup>
</p>

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/assets/readme/nightfall-still.webp">
    <img src="docs/assets/readme/nightfall.webp" alt="暮色掠过镜子，白昼切换为蓝色星夜">
  </picture>
  <br><sup>永夜降临</sup>
</p>

在[「启动皮肤」](docs/guide/macos.md#启动皮肤)里选一款下载，预览并调整播放速度，再点「一键应用」。保持 LongRun 运行，下次启动 Codex 时就能看到。已安装的皮肤可以离线播放，点击画面即可跳过。

[匿名统计](services/relay/README.md#使用统计)记录应用安装、启动和皮肤操作。官网按浏览器、客户端按本机用户分别用随机编号去重，不收集账号、硬件标识或对话。客户端统计默认开启，可在「启动皮肤 → 使用统计」关闭。

### 参与 LongRun

**LongRun 目前只兼容 Codex。** 使用中偶尔会遇到 Bug，尤其是在 Codex 更新之后。遇到问题时，欢迎[提交 Issue](https://github.com/MolMind/LongRun/issues/new)，附上 macOS、Codex 和 LongRun 的版本及复现步骤。

LongRun 由一名开发者维护，现阶段优先跟进 Codex 的更新，暂时难以兼顾其他 Harness。如果你想为 LongRun 添加对 Claude Code 等工具的支持，欢迎一起参与开发和维护。修复 Bug、完善文档或分享测试结果也很有帮助。

可以先在 [Issues](https://github.com/MolMind/LongRun/issues) 里讨论想法，也可以直接[提交 Pull Request](https://github.com/MolMind/LongRun/compare)。**项目维护者会认真审核每一份 PR。**

#### 本地开发

在仓库根目录启动演示，退出演示后运行常规检查。

```sh
swift run LongRun --demo
Scripts/verify.sh
```

[源码导航](docs/project-brief.md) · [测试与打包](docs/development/verification.md) · [Relay 部署与皮肤管理](services/relay/README.md#服务器部署)

测试真实账号或工作区前，请先确认授权范围。提交前请移除账号标识、令牌、配对二维码和本机路径，避免公开原始日志。

LongRun 由 [MolMind](https://github.com/MolMind) 制作，采用 [Apache-2.0](LICENSE) 许可证。Codex、OpenAI 及其他产品名称和标志归各自权利人所有。
