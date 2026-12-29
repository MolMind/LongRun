# LongRun for iPhone

[连接与撤销配对](../../../docs/guide/iphone.md) · [联调协议](WIRE.md) · [服务器部署](../../../services/relay/README.md#服务器部署) · [文档首页](../../../docs/README.md)

SwiftUI 原生客户端，支持 iOS 17 及以上的 iPhone，只依赖系统框架。Mac 保管 Codex 登录，手机通过 Relay 同步已获授权的状态与操作。

## 真机安装

1. 在 Xcode 打开 [LongRun.xcodeproj](LongRun.xcodeproj)，选择 LongRun Scheme 和已连接的 iPhone。
2. 在 **Signing & Capabilities** 启用自动签名，选择自己的开发团队。若 Bundle Identifier 冲突，将 `com.molmind.LongRun.ios` 改为自己的唯一值。
3. 自建 Relay 时，先把 [Pairing.swift](LongRun/Network/Pairing.swift) 的 `productionRelay` 设为自己的 WSS 地址。手机只信任构建时指定的管理服务，真机界面没有手动输入地址或配对码的入口。
4. 在 iPhone「设置 → 隐私与安全性 → 开发者模式」开启开发者模式，按 ⌘R 构建安装。若系统提示不受信任，在「设置 → 通用 → VPN 与设备管理」信任对应开发者，再按[连接指南](../../../docs/guide/iphone.md)扫码。

开发签名的有效期与设备范围由开发账号决定。分发到其他设备还需单独处理发布签名。

## 开发与验证

在仓库根目录运行以下脚本。前两项使用模拟数据，第三项使用本机回环模拟 Relay 和 Mac。

| 命令 | 用途 |
| --- | --- |
| `apps/mobile/ios/Tools/Run-Demo.command` | 在专用模拟器演示待处理、设备切换和资源池编辑。正式构建不含演示数据。 |
| `apps/mobile/ios/Tools/verify.sh` | 在一次性模拟器运行单元和界面测试，检查未签名的 iPhone Release 构建。 |
| `apps/mobile/ios/Tools/verify-relay.sh` | 在一次性模拟器安装临时测试证书，验证 WSS 配对、回执、断线与撤销。 |

用 `xcrun simctl list runtimes` 查看已安装的运行时。`verify.sh` 可通过 `IOS_DEVICE`、`IOS_RUNTIME` 和 `IOS_APPEARANCE` 指定机型、系统和外观。两个验证脚本会输出 `.xcresult` 路径，退出时删除各自的模拟器。

Python 依赖和实际服务器联调见[验证指南](../../../docs/development/verification.md#iphone-与-relay)。实际服务器脚本用临时身份和 Vision 解码生成的二维码，真机相机仍需单独验证。

## 更新素材

从仓库根目录运行 `apps/mobile/ios/Tools/refresh-assets.sh`。脚本用 [LongRunMark.swift](../../../Sources/LongRun/LongRunMark.swift) 生成 App 图标，并同步[品牌标识](../../../website/assets/longrun-mark.svg)和 [Codex 图标](../../../Sources/LongRun/Assets/codex.png)。正常编译无需重新生成。
