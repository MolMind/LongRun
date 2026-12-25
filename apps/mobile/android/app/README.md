# Android app 模块

这里预留 Android 唯一应用模块。后续实现时把 Gradle 模块配置放在本目录，源码和资源放入 `src/main/`，测试分别放入 `src/test/` 与 `src/androidTest/`。

模块只负责 Android 展示、系统生命周期、网络连接和本地安全存储。Relay 协议、设备身份、会话状态和回执语义应与 iOS 端保持兼容，具体协议以 `docs/decisions/` 和 `apps/mobile/ios/WIRE.md` 为准。

当前只有目录说明，没有可编译源码或依赖声明。
