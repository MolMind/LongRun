# 运行、验证与打包

[文档首页](../README.md) · [源码导航](../project-brief.md) · [守护与会话恢复](guard.md)

以下命令从仓库根目录执行。macOS 客户端使用 [Swift 6 和 macOS 14+](../../Package.swift)，本机验证需要 Xcode、Python 3 和可用的图形会话。

## macOS

公开源码可直接进行本地验证。构建联网版本前请先配置[客户端服务地址](../../services/relay/README.md#客户端服务地址)。发布私钥、管理令牌和远程部署目录独立保存在构建机上，不能打进应用。

| 目的 | 命令 |
| --- | --- |
| 使用演示数据体验界面 | `swift run LongRun --demo` |
| 检查图标、运行 Swift 测试、构建并验证原生窗口和菜单栏 | `Scripts/verify.sh` |
| 同时导出浅色、深色及紧凑布局截图 | `Scripts/verify.sh --export-panels`，输出到 `.build/verification/client-<版本号>/` |
| 额外检查隔离的 Codex 后台和桌面实例 | `Scripts/verify.sh --codex`，检查输出中是否跳过桌面探测 |

[图标源文件](../../Resources/Tabler.svg)变更后执行 `python3 Scripts/tabler.py` 更新 [Symbols.swift](../../Sources/LongRun/Symbols.swift)。常规验证会检查两者一致性。授权说明见 [ThirdPartyNotices.txt](../../ThirdPartyNotices.txt)。

## iPhone 与 Relay

本地联调使用隔离模拟器和临时服务。先安装 [Relay 依赖](../../services/relay/requirements.txt)，再按需要运行对应检查。

```sh
python3 -m venv services/relay/.venv
source services/relay/.venv/bin/activate
python3 -m pip install -r services/relay/requirements.txt
python3 -m unittest discover -s services/relay/tests -v
python3 Scripts/skin-demo.py --check
apps/mobile/ios/Tools/verify.sh
apps/mobile/ios/Tools/verify-relay.sh
```

- Relay 测试覆盖路由、授权、皮肤发布和统计。皮肤联调检查目录签名、安装更新、离线读取与统计开关。
- [iPhone 验证](../../apps/mobile/ios/README.md)分别检查原生界面、未签名设备构建和本机 WSS 回环。模拟回执只证明测试链路。
- `Scripts/verify-server-pairing.sh` 会访问[配置的实际服务器](../../services/relay/README.md#服务器部署)，使用临时身份和模拟器。只在获准联调的环境运行。真机相机、签名与网络恢复需要另外检查。

## 守护回归重点

| 场景 | 核对结果 |
| --- | --- |
| 两池并行，同池多会话 | 一侧掉线、重开和停止守护时，另一侧窗口、焦点、草稿与审批保持原状。 |
| 普通换号与低额度接续 | 手动切换不发送消息。接续只作用于已核实的回合。待审批、排队输入、账号变化或丢失回执时不能盲目重发。 |
| 手机与桌面同时操作 | 过期版本或撤销后的设备无法写入。操作提交、原请求关闭和结果确认分别核对。 |

真实账号换号和跨账号接续需在明确授权的测试环境单独验收。记录测试范围、结果和未覆盖项。勿提交账号、令牌、二维码、机器路径、原始日志或未脱敏截图。

## 开源前检查

将准备公开的文件加入暂存区，再执行 `python3 Scripts/check-public.py`。脚本只扫描 Git 索引，检查私有文件名、本机路径、内网地址、服务入口、签名团队和常见凭证格式。它不会输出命中的值，也不会检查历史提交或图片内容。另行核对提交邮箱、截图和发布附件。若发现真实密钥已公开，应先撤销或轮换。

## 交付 macOS 安装包

`Scripts/verify.sh --release` 运行 Release 测试，调用 [Scripts/package.sh](../../Scripts/package.sh) 生成 DMG，并核对只读挂载后的应用签名、启动和原生界面。只交付 `dist/LongRun-<版本号>.dmg`，镜像窗口只展示 LongRun.app 和 Applications 快捷入口。官网更新另见[发布说明](../../website/README.md#发布)。
