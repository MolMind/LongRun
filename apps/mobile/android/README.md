# LongRun for Android

Android 端预留目录。当前仓库还没有 Android 可运行工程、Gradle 配置、签名材料或发布包。这里的 README 用来固定后续接入边界，避免把目录骨架误认为已完成客户端。

## 当前状态

- 状态：目录骨架已建立，功能开发尚未开始。
- 目标：为 Android 手机提供 LongRun 的跨设备查看和受控操作入口。
- 数据来源：通过现有 Relay 与配对协议连接真实 Mac。Android 不直接读取 Mac 工作区、Codex 登录信息或密钥。
- 首版边界：设备、Codex 实例、会话状态、额度快照、待处理事项和操作回执。
- 暂不包含：本地 Codex 守护、账号凭据导入、离线审批队列、模拟真实额度、推送服务和商店发布配置。

## 预期目录

```text
android/
├── README.md
└── app/
    ├── README.md
    ├── src/
    │   ├── main/       Android 应用源码、资源和清单
    │   ├── test/       JVM 单元测试
    │   └── androidTest/设备或模拟器上的集成与界面测试
    ├── build.gradle.kts
    └── proguard-rules.pro
```

`main/` 后续按 Android 标准布局拆分 `kotlin/`、`res/` 和 `AndroidManifest.xml`。共享消息格式应优先复用 `docs/decisions/cross-device-protocol.md` 与 iOS 的 `apps/mobile/ios/WIRE.md`，不要在 Android 端另造一套状态模型。

## 后续落地顺序

1. 确认 Android 最低版本、包名、应用签名和发布渠道。
2. 将跨设备协议中的消息、版本协商、错误和回执整理为可生成或可测试的共享模型。
3. 建立连接、配对、快照同步、断线恢复和待核实回执的单元测试。
4. 再实现设备、会话、账号、资源池和待处理界面。
5. 在真实 Android 设备上验证配对撤销、网络切换、后台恢复和数据清除。

当前没有 `gradlew`、`build.gradle.kts` 或 Android Studio 工程，因此本目录不能执行 Android 构建。开始实现时，应将构建与验证脚本放在本目录内，不要改动 macOS 的 `Package.swift` 和 `Scripts/verify.sh`。
