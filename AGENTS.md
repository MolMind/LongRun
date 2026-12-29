# LongRun 交付约定

- macOS 打包和代码更新后的安装包交付统一使用 `Scripts/package.sh`，只交付 `dist/LongRun-<版本号>.dmg`。镜像窗口只展示 `LongRun.app` 和 Applications 快捷入口。演示体验通过 `swift run LongRun --demo` 启动。
- 常规代码验证使用 `Scripts/verify.sh`。随安装包交付时使用 `Scripts/verify.sh --release`，验证 Release 测试、只读 DMG 中的应用签名与启动以及原生界面。运行说明见 [README](README.md)。

## 版本与皮肤运营

- 用户请求发布、更新策略或皮肤上下架时，使用 `python3 Scripts/longrun-agent.py`。先读 `status` 或 `skins`，变更默认预演，核对用户指定的目标后用同一命令加 `--apply`，再读取结果确认。参数与皮肤 JSON 样例见 [发布指引](docs/guide/mac-updates.md)。
- 只在用户要求强更时使用 `--force`。普通发布用 `--optional --minimum-build <当前 floor>`。发布前先递增版本号和构建号、执行 Release 验证。强更和调整下限可单独运行 `policy`。皮肤草稿和上架分开执行，核对草稿版本后再上架。
- 凭证由脚本按权限读取。避免把令牌和签名密钥写进命令参数、文档、聊天、日志或仓库。官网由发布任务同步。
