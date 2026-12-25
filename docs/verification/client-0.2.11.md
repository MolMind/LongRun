# LongRun 0.2.11 本机预览验证

2026-12-24 运行 `Scripts/verify.sh --release --export-panels`。40 项测试通过，5 项可选 Codex 集成测试跳过。临时签名、压缩包、只读 DMG 内容和 152 张原生窗口与菜单栏渲染尺寸检查通过。

- [资源池开关](client-0.2.11/groups-light.png)和[启动确认](client-0.2.11/createAPI-light.png)。原生点击覆盖取消、确认、关闭。双服务检查覆盖端口和密钥隔离、失效读数返回 429、成员移入生效、移走最后成员停服。
- [守护列表](client-0.2.11/attention-light.png)和[选池](client-0.2.11/groupScope-light.png)。同名会话不会自动获得授权。同池第二次绑定、守护中开启 API、API 运行中申请守护均被拦截。临时目录跨进程检查覆盖绑定与发送意图恢复。
- [统计](client-0.2.11/statistics-light.png)按 UTC 自然日累计，包含守护等待时间，Token 仅显示能核实的估算。

只验证本机模拟响应和隔离测试数据。未验证真实账号登录和模型调用。普通版仅跟踪一个独立窗口，未启用跨账号接力或自动续跑。
