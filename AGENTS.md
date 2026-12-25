# LongRun 交付约定

- macOS 打包和代码更新后的安装包交付统一使用 `Scripts/package.sh`，只交付 `dist/LongRun-<版本号>.dmg`。镜像内包含 `LongRun.app`、Applications 快捷入口和使用说明。演示体验通过 `swift run LongRun --demo` 启动。
- 常规代码验证使用 `Scripts/verify.sh`。随安装包交付时使用 `Scripts/verify.sh --release`，验证 Release 测试、只读 DMG 中的应用签名与启动以及原生界面。运行说明见 [README](README.md)。
