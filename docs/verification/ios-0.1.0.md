# LongRun iOS 0.1.0 验收记录

2026-12-24 · SwiftUI 原生 iPhone 客户端

## 交付位置

- [Xcode 工程](../../apps/mobile/ios/LongRun.xcodeproj)
- [运行示例脚本](../../apps/mobile/ios/Tools/Run-Demo.command)
- [客户端说明](../../apps/mobile/ios/README.md)
- [本地联调约定](../../apps/mobile/ios/WIRE.md)

## 产品路径

原生界面覆盖待处理聚合、设备切换、设备到 Codex 到会话的层级、账号目录、资源池成员管理、配对邀请、权限选择、Mac 批准、结构化决定、审批、普通追问、暂停与继续、来源结果、目标状态、回执、断线状态、草稿恢复和撤销配对。

界面只呈现来源 Mac 发布的会话事实。手机不显示工具调用、终端、测试明细、文件列表或完整会话正文。额度圆环和账号、资源池横条直接展示来源读数。

## 测试证据

| 检查 | 结果 |
| --- | --- |
| iPhone 17 Pro · iOS 26.1 · `LongRun` Scheme | 33 tests passed, 0 failed, 0 skipped |
| iPhone SE (3rd generation) · iOS 18.5 · 深色 · `Tools/verify.sh` | 33 tests passed, 0 failed, 0 skipped |
| WSS 本地联调 · iPhone 16 · iOS 26.1 | 2 tests passed, 0 failed |
| macOS 原有回归 `Scripts/verify.sh` | 50、72、6 三组测试通过，184 个原生渲染通过 |
| Release arm64 iPhone 构建 | 成功，最低 iOS 17.0，未签名 |
| Swift 格式检查 | 已运行 `xcrun swift-format format`，构建和测试通过 |

WSS 联调覆盖过期邀请、拒绝、重复邀请、两个来源 Mac、事件缺口重新同步、资源池回执、提交断线、重连、幂等、撤销和应用重启。测试端仅在本次创建的模拟器与回环 WSS 进程中使用虚构数据。

## 代表截图

![待处理聚合](ios-0.1.0/01-inbox.png)
![结构化决定](ios-0.1.0/02-decision.png)
![设备切换](ios-0.1.0/06-switch.png)
![设备和 Codex](ios-0.1.0/07-devices.png)
![离线结果与目标状态](ios-0.1.0/09-offline.png)
![资源池](ios-0.1.0/10-pools.png)
![草稿和输入键盘](ios-0.1.0/18-draft.png)
![普通追问](ios-0.1.0/19-followup.png)
![网络配对权限](ios-0.1.0/16-network-review.png)
![网络回执已处理](ios-0.1.0/17-network-observed.png)
![辅助功能特大字号](ios-0.1.0/a11y-large-text.png)

## 交付边界

此版本没有接入线上 Relay、正式 Mac 配对服务、APNs、真实账号或 Codex 写回服务。普通构建的远端写入能力保持关闭。Debug 回环测试和内存示例会完整演示写入与回执状态，Release 仅包含生产读取路径和协议客户端。真机安装需要开发者团队签名，当前交付的是可打开的 Xcode 工程和未签名 Release 构建。

手机密钥存入本机钥匙串，快照和文字草稿使用 AES-GCM 加密。当前正文保密依赖 WSS，测试协议没有启用端到端正文加密。正式三端协议仍需 Mac、Relay 和手机共同冻结后再开启远端写入。
