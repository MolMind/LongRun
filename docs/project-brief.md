# LongRun 项目概览

[文档首页](README.md) · [Mac 使用指南](guide/macos.md) · [iPhone 连接指南](guide/iphone.md)

LongRun 在 Mac 上守护原生 Codex 窗口。一个资源池可以关联多个账号，一个受守护的窗口可以包含多个项目和会话。LongRun 记录额度和运行状态，用户仍在 Codex 里工作。

## 哪些操作会影响任务

- **查看额度**。关联本机登录可以读取额度。守护主窗口时可先只监控，启用续跑会重开窗口。
- **切换账号**。手动换号只重开目标窗口，不发送新消息。主窗口与使用默认登录的 Codex CLI 共享账号。独立窗口按池保留项目和会话目录。
- **接续任务**。LongRun 先核对同池候选账号、原会话和输入状态，再尝试切换和接续。审批、问题和无法确认的结果留给用户处理。详见[守护与会话恢复](development/guard.md)。
- **手机操作**。iPhone 通过 Relay 联系来源 Mac。Mac 检查设备权限、目标和当前状态后执行操作。撤销配对、停止守护和退出 Codex 是三个独立动作。

## 源码导航

| 位置 | 职责 |
| --- | --- |
| [LongRun](../Sources/LongRun/) | macOS 窗口、菜单栏、守护调度、设备管理和启动皮肤 |
| [LongRunCore](../Sources/LongRunCore/) | 资源池、额度、守护账本、统计与远程操作状态 |
| [LongRunCodex](../Sources/LongRunCodex/) · [LongRunHost](../Sources/LongRunHost/) | 登录、实例与会话连接、换号、配对和辅助进程 |
| [LongRunAPI](../Sources/LongRunAPI/) | 仅监听本机回环地址的模拟 API |
| [iOS](../apps/mobile/ios/) · [Relay](../services/relay/) | iPhone 客户端、设备中继和皮肤服务 |
| [Tests](../Tests/) · [Scripts](../Scripts/) | [自动化验证与 macOS 交付](development/verification.md) |
| [website](../website/) | 中英文静态官网 |

[Android](../apps/mobile/android/) 和 [Windows](../apps/windows/) 目前只有规划说明，尚无可构建的客户端。
