# LongRun 与原版 Codex 共用后台的隔离验证

2026 年 12 月 24 日 · LongRun 0.2.16 · Codex 26.1218.51550 · 内置 CLI 0.180.0-alpha.5.1

## 结论

结构化问题和审批已在隔离环境接入 LongRun 的 `CodexChannel` 请求通知与原路写回。详见[远程管理协议](../decisions/remote-management-protocol.md)和[验证清单](remote-management-validation.md)。本页记录先前的共用后台实验和原版桌面的非干扰边界。

LongRun 可以在同一个 **隔离的官方 App Server** 上建立两个连接。观察连接能读到用户连接创建的线程、轮次、队列和额度中断。两个会话同时存在时，LongRun 只会检查被授权的那一条，会话 B 的活动轮次和队列保持不变。

这还不能证明 LongRun 能安全接管用户已经打开的原版 Codex 窗口。当前原版接口没有给 LongRun 一个“在服务端接受请求的瞬间，确认失败轮次仍是最新且没有草稿、排队输入或人工恢复”的原子条件。因此日常会话的自动续跑继续关闭。

## 共用后台与额度恢复测试

所有写入都发生在随机临时目录、未登录的官方后台和本机模拟 Responses 服务中。没有读取真实会话正文，没有向真实会话发送消息或入队，没有切号、刷新真实凭证或重启原版 Codex。

## 独立窗口登录实测

用户完成独立 Codex 窗口登录后，LongRun 使用该窗口的临时档案做了三项只读检查。`codex login status` 报告已登录。用同一档案启动一次标准输入输出 App Server 后，`initialize`、`account/read` 和不带会话 ID 的 `account/rateLimits/read` 均成功返回。检查没有调用模型，也没有发送轮次或队列请求。

这证明独立窗口的登录身份和额度接口可被 LongRun 的只读通道使用。窗口当前的 GUI 进程使用独立的 `exec-server` 远程连接，未暴露可供 LongRun 直接接入的本地 App Server 控制端点。因此这一步仍不能证明 LongRun 已经加入该 GUI 的现有后台，也不能授权日常会话自动续跑。

后续经授权，另启无窗口 App Server 复用了独立档案的登录状态。新建的 A 到 D 四条持久线程验证了真实结果、第二连接追问、命令审批取消、阻塞式选择重连，以及异步选择在后台重启后的历史读取和新轮次写回。该实验未连接窗口进程或已有会话。

## 合并“会话守护与移动端远程管理”研究

目标会话对 Orca 源码的整理补充了一个重要边界。手机操作必须分成三条路径，不能把所有操作都编码成普通消息。

| 手机操作 | 主机应做的事 | LongRun 当前验证 |
| --- | --- | --- |
| 发送新的任务要求 | 以新的 `clientUserMessageId` 启动下一轮，并核对当前轮次和队列 | 隔离后台可验证回执。日常 GUI 仍关闭自动发送 |
| 回答 Codex 的结构化问题 | 绑定原始请求、会话、轮次和问题版本，由收到请求的连接回应 | 已验证多题、并发、重连、独立客户端先答和真实模型在原轮次回显 |
| 命令或文件审批 | 按服务端提供的单次选项回应，分别核对写回与执行结果 | 隔离环境已验证命令允许及取消、文件允许及拒绝。真实模型只测试取消命令审批 |

Orca 的可复用设计是由 Mac 主机持有 Codex 连接，手机只连接主机提供的会话投影。主机向手机推送历史、当前请求和状态，手机提交的回答带 `sessionId`、`threadId`、`turnId`、`requestId`、`expectedRevision` 和接管代次。主机先持久化决定，再核对请求仍由自己持有，最后调用原始连接回应。提交成功、写回成功和观察到 Codex 后续执行要分开显示。

这组设计可以进入 LongRun 的下一阶段，但不能绕过当前验证结论。独立 GUI 没有可复用的外部后台端点时，手机端最多能查看 LongRun 已经读到的状态，不能安全回答原生问题或审批。额度恢复自动续跑也必须继续使用独立的守护门槛，不能借移动端消息通道绕过草稿、队列和人工接管检查。

本轮合并后的隔离回归命令如下，涵盖守护、同后台双连接、线程归属、队列和额度恢复规则。

```sh
LONGRUN_TEST_CODEX=1 swift test --filter 'ExistingThreadTests|ServerFixtureTests|GuardTests'
```

该命令最新通过。它验证的是协议层和临时后台，不代表已接入用户当前的 GUI 会话。

| 场景 | 结果 |
| --- | --- |
| 同一后台的两个会话 | A 因额度中断后恢复。B 同时处于运行中。A 只产生一次受控续跑，B 的轮次、用户消息和活动状态保持不变 |
| 用户已完成手动继续 | LongRun 复查到新轮次后不再发送，旧失败记录被清掉 |
| 用户正在运行中 | LongRun 看到 `active` 或 `activeUnverified` 时不发送 |
| 用户已排队下一条消息 | LongRun 连续复查两次，队列中的客户端消息标识和顺序保持不变，不启动守护请求 |
| 用户继续后断开观察连接 | 重新连接并从磁盘载入旧记录后，不补发旧失败轮次 |
| 缺少编辑器或提交瞬间证明 | 状态改为 `missingProof` 或 `uncertain`，发送次数为零 |
| 带旧轮次编号的迟到 `turn/start` | 原版后台仍接受并创建新轮次。`parentTurnId` 和 `rootTurnId` 只记录来源，不能阻止迟到请求 |
| `turn/steer` | 只接受活动轮次。失败轮次被拒绝，不能用来恢复额度中断 |
| `thread/sample` | 能按 `expectedTurnId` 读取一次独立结果，不能创建可继续执行的原会话轮次 |

“手动继续不再发送”在可观察到的新轮次、运行中状态、排队状态和断线重连场景均通过。提交前最后一瞬间仍属于竞态。测试中用一个只存在于测试协调器里的代次标识模拟了这个保证，真实桌面没有同等的提交锁，因此不能把这一项当作日常安全证明。

## 同一个后台与同一个桌面

官方 App Server 文档把 `turn/start` 定义为创建新轮次，把 `turn/steer` 限定为活动轮次，并要求 `expectedTurnId` 匹配当前活动轮次。[Codex App Server 文档](https://learn.chatgpt.com/docs/app-server)

本轮曾做过一次隐藏空白桌面实例的连接探测。即使配置了隐藏和禁止激活，原版测试实例仍短暂抢到前台。发现后立即关闭了这个新建的空白实例。原 Codex 进程和受检配置没有改变，也没有向真实会话发送或排队消息。之后所有验证都改为无窗口的 Swift 测试。窗口探测脚本现在会在已有 Codex 进程时直接跳过，并在启动前后再次检查进程列表。

## 复现

```sh
LONGRUN_TEST_CODEX=1 swift test --filter 'SharedGuardTests|ExistingThreadTests|ServerFixtureTests|GuardTests'
```

新增隔离测试位于 [SharedGuardTests.swift](../../Tests/LongRunCodexTests/SharedGuardTests.swift)。窗口启动保护位于 [probe-window.sh](../../Scripts/probe-window.sh) 和 [Desktop.swift](../../Sources/LongRunCodex/Desktop.swift)。

这次共用后台实验时 Debug 和 Release 回归均通过，共 67 个测试，包含 8 个参数化守护情形、双会话、排队、断线重连和协议拒绝样本。后续连接层回归单独见[远程管理验证清单](remote-management-validation.md)。
