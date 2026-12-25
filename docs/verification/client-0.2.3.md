# LongRun 0.2.3 界面预览与验收

2026 年 12 月 24 日 · Build 5 · Apple 芯片 Mac · macOS 27.3 · Swift 6.4.2

[交互设计](../client-design.md) · [矢量标记](client-0.2.3/LongRun.svg) · [应用图标](client-0.2.3/LongRun-1024.png) · [上一版验收](client-0.2.2.md)

## 界面对照

打开本地 `dist/0.2.3/LongRun Demo.app`，点左下角「演示」切换场景。下图均为原生窗口使用虚构数据渲染的画面。

| 0.2.2 | 0.2.3 |
| --- | --- |
| ![原守护看板](client-0.2.2/attention-light.png) | ![新版守护看板](client-0.2.3/attention-light.png) |
| ![原资源池](client-0.2.2/groups-dark.png) | ![新版资源池](client-0.2.3/groups-dark.png) |
| ![原账号列表](client-0.2.2/accounts-light.png) | ![新版账号表格](client-0.2.3/accounts-light.png) |
| ![原小窗口](client-0.2.2/compactPool-light.png) | ![新版小窗口](client-0.2.3/compactPool-light.png) |

## 验证范围

使用 `Scripts/verify.sh --release --export-panels` 检查应用与本地预览包。Swift Testing 通过 37 项，跳过 5 项需显式启用原版 Codex 的测试。

- 在 1180 × 760 和 860 × 540 点的隔离测试窗口中，点击「下次重置」打开对应账号的额度详情。最小尺寸下可直接点击「守护对话」。列表与看板切换、停止守护和 Esc 返回通过。
- 确认菜单栏空闲图标为 21 点单色模板，客户端使用彩色标记。普通版和演示版的图标文件相同。上方的 1024 像素图标从打包后的 ICNS 提取。
- 验证账号跨池、拖回未分配、拖动建池、撤销、拖动池名调序和边缘滚动。验证窗口缩放、悬停提示位置、菜单栏关窗重开和本机模拟 API 启动确认。
- 检查浅深外观、紧凑窗口、长名称、搜索命中、空状态、拖放反馈与菜单栏布局。尺寸检查覆盖 146 个渲染结果，保留其中 62 张窗口截图供查看。
- 本机临时签名、ZIP 解压校验、DMG 只读挂载比对和 SHA-256 校验通过。未公证或对外发布。

本轮使用隔离档案和模拟服务，未登录真实账号或操控日常 Codex。真实任务仍需本人回到原窗口继续。
