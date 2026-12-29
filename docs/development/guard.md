# 守护与会话恢复

[文档首页](../README.md) · [Mac 操作说明](../guide/macos.md) · [验证方法](verification.md)

## 窗口和会话归属

[资源池](../../Sources/LongRunCore/Pools.swift)用稳定的 `environmentID` 标记环境。账号归属、运行中的登录与会话记录分别管理。重命名、排序或移动成员不能让另一个窗口自动接管会话。不同池的实例仍可能访问同一份项目文件。

[守护账本](../../Sources/LongRunCore/Ledger.swift)按池记录窗口绑定，按目标记录各会话和回合。[监控器](../../Sources/LongRun/Monitor.swift)重新连接时核对账号、环境、主机与实例。窗口标题、进程号或先前缓存都不足以证明归属。一个池启用本机 API 后不能同时用于守护。

## 三条操作路径

| 路径 | 允许的操作 | 实现 |
| --- | --- | --- |
| 主窗口额度监控 | 读取当前登录与额度，保留窗口。启用续跑时重新建立受控连接。 | [NativeMain](../../Sources/LongRun/NativeMain.swift) · [MainGuard](../../Sources/LongRun/MainGuard.swift) |
| 手动换号 | 验证目标账号后启动或重开对应窗口。恢复会话不发送新回合。 | [InstanceSwitch](../../Sources/LongRunCodex/InstanceSwitch.swift) · [MainHandoff](../../Sources/LongRunCodex/MainHandoff.swift) |
| 低额度自动切换 | 仅在守护允许接续时，核对同池账号，按原线程和回合逐一尝试恢复。 | [AccountWindow](../../Sources/LongRun/AccountWindow.swift) · [Guard](../../Sources/LongRunCore/Guard.swift) |

普通重开与自动接续必须分开。前者可以调用 `thread/resume` 重新打开线程。后者还需验证原回合及队列，才允许发起 `turn/start`。用户手动停止、正常完成、长时间无输出都不能单独触发接续。

## 低额度切换的检查顺序

1. **读数**。依据[当前账号的有效读数](../../Sources/LongRunCore/Quota.swift)判断，池平均值仅供展示。最紧窗口剩余 ≤ 10% 时预查候选，≤ 2% 时核对是否有回合需要接续。候选须同池、空闲、身份不同、模型可用且有效余量超过 2%。
2. **清单**。`rotationTargets` 核对实时会话与账本。已关闭标签的安全记录可以保留绑定。存在未知归属、重复线程、待审批、待回答、编辑中或排队的输入时暂停。独立窗口还要确认候选能读取原会话。
3. **切换**。停止原回合前再次核对连接、窗口、账号和队列。只中断已核实的运行回合。目标窗口就绪后，将新归属与待接续回合的一次性记录一起写入账本，再尝试发送。
4. **确认**。逐条核对原会话。窗口重开成功只说明窗口可用。中断后失联、部分恢复或结果无法确认时，保留待核对提示，避免自动重发。草稿只尝试回填到匹配的空输入框。

额度耗尽后，Codex 可能把会话标为 `systemError`。关闭主窗口前和目标账号接续前，守护都要确认原线程的最新回合 ID 一致、状态为 `failed`、错误为 `usageLimitExceeded`、有结束时间且输入队列为空。其他错误仍会阻止切换。只读检查失败时允许重新核对。发起中断或开始关闭窗口后，结果不明时暂停重试。自动切换期间点击恢复不会再启动第二次操作。

## 手机操作与并发

[PhonePairing](../../Sources/LongRun/PhonePairing.swift) 对来源设备、权限、会话版本、连接和当前守护进行复查。审批与问题回复必须使用持有原请求的连接和原始请求 ID。[远程账本](../../Sources/LongRunCore/Remote.swift)在写回前持久化提交标记，拒绝重复决定。连接失效后，旧请求和领取权不能迁移给另一条连接。

[手机换号](../../Sources/LongRun/PhoneMain.swift)还要求主窗口守护显式授权、实时连接、窗口空闲和可确认的空输入框。手机操作与同池自动切换互斥。跨端状态与回执判定见[联调协议](../../apps/mobile/ios/WIRE.md)。
