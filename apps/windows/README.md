# LongRun for Windows

Windows 端预留目录。当前仓库还没有 Windows 可运行工程、客户端源码、安装器、签名材料或发布包。该目录用于承接后续桌面端开发，不改变现有 macOS Swift Package 的构建流程。

## 当前状态

- 状态：目录骨架已建立，功能开发尚未开始。
- 目标：在 Windows 上提供 LongRun 的桌面管理界面，并连接同一套跨设备 Relay 与配对协议。
- 数据来源：通过授权的 Relay / Mac 端获取设备、会话、额度和操作回执。Windows 不直接读取 macOS 工作区或 Codex 凭据。
- 首版边界：设备与 Codex 实例列表、会话状态、待处理事项、额度快照、配对和回执展示。
- 暂不包含：Windows 本地 Codex 守护、跨平台凭据迁移、未确认的自动账号切换、服务端部署、自动更新和商店发布。

## 预期目录

```text
windows/
├── README.md
├── src/          Windows 客户端源码、资源和协议适配
├── tests/        单元、协议和 UI 自动化测试
├── installer/    安装器工程与发布说明
└── scripts/      本端构建、验证和打包脚本
```

UI 框架、语言、最低 Windows 版本和安装格式尚未锁定。选择框架时需要同时评估窗口生命周期、通知、系统托盘、DPI、多屏、键盘操作、网络恢复和代码签名。共享协议以 `docs/decisions/cross-device-protocol.md`、`docs/decisions/cross-device-v1-plan.md` 和 iOS `apps/mobile/ios/WIRE.md` 为准。

## 后续落地顺序

1. 确认 Windows UI 技术栈、支持版本、包名、签名和发布渠道。
2. 先实现协议模型、配对、设备快照和回执状态，再实现桌面界面。
3. 建立 Windows 本地 Relay fixture、协议测试和隔离账号测试。
4. 验证窗口恢复、系统托盘、通知、DPI、多屏、网络断开恢复和卸载清理。
5. 最后再决定 MSIX、传统安装器或其他分发形式，并配置受信任签名。

当前没有 Windows 工程或构建入口，因此本目录不能执行 Windows 构建。Windows 的构建、测试和打包脚本应留在 `apps/windows/scripts/`，不要复用只适用于 macOS 的 `Scripts/package.sh`。
