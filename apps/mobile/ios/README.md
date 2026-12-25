# LongRun for iPhone

SwiftUI 原生客户端 0.1.0，面向 iOS 17 及以上的 iPhone。工程自带图标与素材，可以直接用 Xcode 打开。应用只依赖系统框架。

[原型](../../../docs/mobile/prototype.html) · [手机产品范围](../../../docs/decisions/mobile-product-scope.md) · [跨设备方案](../../../docs/decisions/cross-device-v1-plan.md) · [本地联调协议](WIRE.md) · [验收与截图](../../../docs/verification/ios-0.1.0.md)

## 直接连接

正式手机入口只连接真实 Mac。首次启动点「扫描连接」直接打开相机。扫码后核对指纹、选择只读权限并请求 Mac 批准。真机的 Debug 和 Release 构建都不提供示例、手动配对码或地址输入。

开发验证可以使用 [Run-Demo.command](Tools/Run-Demo.command)。它只用于隔离模拟器和自动化测试，不属于手机端正式使用路径。

```sh
apps/mobile/ios/Tools/Run-Demo.command
```

开发时打开 [LongRun.xcodeproj](LongRun.xcodeproj)，选择 iPhone 模拟器后按 ⌘R。开发验证脚本使用同一套 SwiftUI 界面和内存 fixture。

| Scheme | 启动行为 |
| --- | --- |
| LongRun | 正常连接入口。首次启动直接显示「扫描连接」，只通过相机扫描 Mac 二维码。 |

Release 构建不包含示例数据。真机调试需要在 LongRun target 的 Signing & Capabilities 选择自己的开发团队。

## 开发验证路径

下面路径只适用于 `Run-Demo.command` 创建的隔离模拟器，不代表正式手机连接后的内容。正式手机只显示连接 Mac 和真实 Relay 数据。

1. 打开 **待处理 → Landing page QA**，选导航方案并提交。查看回执怎样从已提交变为已处理。进入「夜间任务」可单独练习批准或拒绝。
2. 进入 **账号**，点右上角切换到家庭 Mac mini，查看离线读数和需要在该 Mac 登录的账号。切回工作室后，在 **资源池** 新建池、选择成员并保存，也可以关闭弹层放弃调整。
3. 在 **设备 → MacBook Pro → Orca 交互研究** 分别确认暂停、继续。在家庭 Mac mini 的会话里展开「本轮结果」，离线时没有发送入口。
4. 在开发验证模拟器中进入 **设备 → 扫描连接 → 查看示例邀请** 勾选所需权限，再点「请求 Mac 批准 → 模拟 Mac 批准 → 完成」。这条路径只用于隔离的 Debug fixture，不属于正式手机入口。新设备 Mac Studio 有两个 Codex 实例。「回答问题与审批」允许填写文字回答，「追问、暂停与继续」允许在「首页改版」发送追问。可以分别授权，验证两者相互独立。

任务只显示来源提供的状态、结果与剩余额度。卡片圆环表示剩余额度。账号和资源池使用横条，池读数按可计入的非 API Key 成员平均，读数不全时显示「—」。账号登录状态属于来源 Mac。

## 连接范围

- NAS Relay 容器已部署并通过 NAS 内部健康检查，当前临时公网入口是 `https://api.gameghostgo.com/LongRun/`，实时地址是 `wss://api.gameghostgo.com/LongRun/v1/ws`，API 地址是 `https://api.gameghostgo.com/LongRun`。Mac 仍是会话和写回权限的唯一来源，手机只接收已授权的有限快照和回执。
- 完整写入交互可在内存示例及 Debug 模拟器的本机回环 WSS 测试中验证。联调时使用独立测试进程模拟中继和来源 Mac。测试进程不读取 LongRun 的 Mac 工作区、Codex 登录信息或真实会话。
- 手机通过设备、Codex 实例和会话三个 ID 定位来源。恢复前台后先认证并获取快照，遇到版本缺口重新同步。离线保留最后状态和未发送文字，审批与选择不会变成离线队列。已提交后断线的请求标为待核实，不自动重发。
- 手机密钥保存在本机钥匙串，采用 [kSecAttrAccessibleWhenUnlockedThisDeviceOnly](https://developer.apple.com/documentation/security/ksecattraccessiblewhenunlockedthisdeviceonly)。快照、关联回执、未发送文字和配对记录用 AES-GCM 加密并排除备份。应用没有 Codex 凭据字段。
- 当前仅在前台同步，默认只申请查看守护会话。写回、APNs、真机相机和发布签名需要独立验收。

## 连接 Mac

1. 在 Mac 打开新版 LongRun，点侧边栏的二维码。第一次连接需要 Mac 已有 NAS 注册配置，或能以 SSH 别名 `Nas` 登录。应用将密钥保存在 Mac 钥匙串。
2. iPhone 点「扫描连接」，允许相机权限，扫描 Mac 上的二维码。二维码最多有效 5 分钟，只能配对一次。保持 Mac 二维码卡片打开，到期会自动刷新。
3. 确认扫描的是自己的 Mac 后，按需勾选查看账号及资源池的权限，点「请求 Mac 批准」。Mac 点「批准配对」。
4. iPhone 点「完成」，在「设备」中查看在线状态。Mac 没有守护会话时列表为空。保持 Mac 的 LongRun 运行，手机回到前台后会重新同步。

## 真机安装

本地使用 Xcode 开发签名。安装前核对目标设备和开发团队。

1. 打开 `LongRun.xcodeproj`，选择 `LongRun` Scheme 和已连接的 iPhone。
2. 在 target 的 **Signing & Capabilities** 中勾选 **Automatically manage signing**，在 **Team** 选择自己的开发团队。若 Bundle Identifier 冲突，将 `com.molmind.LongRun.ios` 改成自己的唯一值。
3. 在 iPhone 的「设置 → 隐私与安全性 → 开发者模式」打开开发者模式，按 ⌘R 构建并安装。
4. 首次启动若提示不受信任，在「设置 → 通用 → VPN 与设备管理」信任该开发者，然后重新打开 LongRun。
5. 配对时必须扫描由 `wss://api.gameghostgo.com/LongRun/v1/ws` 生成的邀请二维码。真机客户端不提供手动地址或配对码输入，也会拒绝明文 Relay。

真机安装的是开发签名版本，有效期和可安装设备由 Apple 账号类型决定。面向其他设备分发需要 TestFlight 或 App Store 签名流程，当前仓库没有生成这类发布包。

## 在仓库中验证

从仓库根目录运行 `Scripts/verify-nas-pairing.sh` 可选验证正式公网入口。测试为 Mac 和全新 iPhone 模拟器生成临时身份，用 Vision 解码 Mac 实际生成的二维码，验证签名、权限、邀请不可复用、重连和撤销。测试不读取日常 Codex 内容，仍需单独使用真机验证相机。

以下测试只使用本机环境。

```sh
cd apps/mobile/ios
Tools/verify.sh
IOS_DEVICE="iPhone SE (3rd generation)" IOS_RUNTIME=com.apple.CoreSimulator.SimRuntime.iOS-18-5 IOS_APPEARANCE=dark Tools/verify.sh
Tools/verify-relay.sh
```

`verify.sh` 使用一次性模拟器运行单元测试与界面测试，并构建未签名的 iPhone Release 产物。第二行验证命令可按已安装的运行时选择具体机型和外观。通过 `xcrun simctl list runtimes` 查看本机运行时。

`verify-relay.sh` 额外依赖 Python 3、`websockets` 与 `cryptography`，已在 websockets 15.0.1 和 cryptography 49.0.0 下运行。只在本次创建的模拟器内加入临时测试证书。脚本退出时删除该模拟器与证书文件，保留 `build/relay.*/` 内的事件记录和 Xcode 测试结果。两个脚本都会输出对应的 `.xcresult` 所在目录。

如果更新 Mac 标识，可在仓库中执行 `Tools/refresh-assets.sh`。它使用桌面端的 [LongRunMark.swift](../../../Sources/LongRun/LongRunMark.swift) 生成 1024 像素 App 图标，并同步 [品牌标识](../../../docs/mobile/longrun-mark.svg) 与 [Codex 图标](../../../Sources/LongRun/Assets/codex.png)。正常编译无需重新生成素材。
