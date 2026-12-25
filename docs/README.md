# LongRun 文档索引

这里保留 LongRun 的公开产品边界、设计决策、原型资料和可复核记录。日常下载、平台入口和使用方式统一放在 [LongRun 官网](https://molmind.cn/LongRun/) 与仓库根目录的 [README](../README.md)。

## 产品与界面

| 文档 | 内容 |
| --- | --- |
| [立项与执行边界](project-brief.md) | 产品定位、首版范围、账号授权和恢复边界 |
| [客户端交互设计](client-design.md) | macOS 客户端的窗口、菜单栏、账号和守护交互 |
| [菜单栏布局与样式](panel-design.md) | 菜单栏面板的视觉基准和状态呈现 |
| [跨设备 v1](cross-device-v1.md) | Mac、手机与 Relay 的连接范围 |
| [手机端原型](mobile/README.md) | iPhone 原型和模拟器入口 |

## 设计决策

[`decisions/`](decisions/) 收录 ADR、跨设备协议、手机范围、资源池和远程管理等设计决策。涉及协议或授权边界的改动，先更新对应决策文档，再修改实现。

## 原型与素材

[`prototypes/`](prototypes/) 保存交互原型和提示词。菜单栏视觉素材位于 [`panel/`](panel/)，手机标识与原型位于 [`mobile/`](mobile/)。这些资料用于设计追溯，不代表已经完成的原生或真实设备实现。

## 验证记录

[`verification/`](verification/) 保留可公开、经过脱敏的 Markdown 结论和必要截图。原始日志、临时实验脚本和本机路径不属于公开文档，写入位置和提交边界见 [`verification/README.md`](verification/README.md)。

## GitHub 提交边界

- 可以提交不含账号标识、令牌、私有地址、机器绝对路径和原始日志的 Markdown 说明。
- 不提交 DMG、构建目录、Xcode 状态、运行数据库、密钥、证书、未经审查的临时截图、原始验证日志和临时实验目录。
- 生成验证截图时使用 `Scripts/verify.sh --export-panels`。输出位于 `.build/verification/`，不会进入 GitHub。
- 公开前重新检查文档中的图片链接、命令输出和本机路径，确保没有把本地环境误写进仓库。
