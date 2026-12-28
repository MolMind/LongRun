<div align="center">
  <img src="website/assets/longrun-mark.svg" width="78" alt="LongRun">
  <h1>LongRun</h1>
  <p><strong>让长任务，安静地跑下去。</strong></p>
  <p>
    <a href="https://molmind.cn/LongRun/">官网</a> ·
    <a href="README.en.md">English</a> ·
    <a href="https://github.com/MolMind/LongRun">GitHub</a>
  </p>
</div>

LongRun 是一款开源的原生 macOS 菜单栏工具，为 Codex 的长任务提供一个安静的守护层。它观察已经授权的任务状态，记录明确的额度中断，等待资源恢复，在确认原对话仍然安全时回到原处继续工作。

LongRun 不替代 Codex 的界面和权限。审批、业务问题、任务内容和完成判断仍然属于 Codex 与用户。LongRun 只展示 Harness 提供的任务信息，并保留自己的守护记录、额度读数和验证回执。

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="website/assets/overview.png">
  <img src="website/assets/longrun-flow.gif" width="100%" alt="LongRun 动态宣传图，依次展示守护概览、账号额度、菜单栏浮窗、手机连接和手机额度">
</picture>

<p align="center"><a href="website/assets/longrun-flow.mp4">观看高清宣传片（MP4）</a></p>

## 快速开始

前往 [LongRun 官网](https://molmind.cn/LongRun/) 查看下载入口、平台支持和使用方式。

## [Codex 启动皮肤](https://molmind.cn/LongRun/zh.html#skins)

在 LongRun 的「启动皮肤」里选一款喜欢的动画，按需下载，预览并调整播放速度，再点「一键应用」。保持 LongRun 运行，下次启动 Codex 就能看到。已安装的皮肤可离线播放，点击画面即可跳过。

## LongRun 的定位

- 记录明确的额度中断，等待资源恢复，再核对身份、模型、原对话和用户输入。
- 管理本机账号与资源池，展示额度窗口、重置时间、最近读数和守护状态。
- 继续使用 Codex 原生界面，不建立新的聊天窗口，不代替用户审批。
- 只在明确分配的资源池上提供监听 `127.0.0.1` 的本机模拟服务。

## 开源范围

仓库公开 LongRun 的 macOS 客户端、手机端原型、静态官网、构建脚本和公开设计资料。项目使用 [Apache-2.0](LICENSE) 许可证。

涉及账号授权、真实额度或用户日常环境的改动，请先确认授权范围，并在提交前移除账号标识、令牌、机器路径和原始运行日志。

## 参与 LongRun

欢迎通过 Issue 和 Pull Request 讨论产品边界、代码改进和可复现的公开问题。日常使用和下载入口统一放在官网。

---

LongRun 由 [MolMind](https://github.com/MolMind) 制作。Codex、OpenAI 及其他产品名称和标志归各自权利人所有。
