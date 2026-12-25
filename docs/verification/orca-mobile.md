# Orca 的 Codex 手机交互与 LongRun 可行性

2026-12-24 · [Orca 源码快照](https://github.com/stablyai/orca/tree/c63bd25e41f41c9193d79129d5db9c422f4fac29) · [多端单仓库讨论稿](../decisions/repository-layout.md)

本次静态分析聚焦结构化聊天，未运行 Orca。以下保留研究时的能力判断。后续 LongRun 已在隔离环境接入请求通知和写回，实测结果见[远程管理验证清单](remote-management-validation.md)。

## 1. 同样是手机点选 B，Codex 可能需要三种不同操作

| 电脑端实际状态 | 手机如何处理 | 研究时的 LongRun 独立环境 |
| --- | --- | --- |
| 普通回复中询问 A 或 B，轮次已结束 | 给原线程发送下一条用户消息 | 有消息回执基础，仍需排除并发误发 |
| 当前轮停在结构化问答 | 向尚未失效的请求交回答案 | 能识别等待标记，未证明能取得原请求并回应 |
| 命令或文件修改需要审批 | 按原请求允许的选项明确授权 | 沿用原生审批，须单独验证权限和响应归属 |

把三者都处理成发一条「B」可能让原请求继续等待，甚至把用户输入送入另一轮。最适合首先验证的是授权会话的结果回看和提醒。

## 2. Orca 如何把内容送到手机

1. 主机管理 [App Server 连接](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/src/main/codex/app-server/codex-app-server-connection.ts#L41)，通过 [打开线程](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/src/main/codex/structured/threads/codex-structured-thread-open.ts#L121) 的 thread/start 或 thread/resume 建立上下文。LongRun 只读观察时不应假定 resume 无副作用。
2. [历史分页](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/src/main/codex/structured/threads/codex-structured-thread-history-pages.ts#L140) 调用 thread/turns/list。可先用 summary 选择轮次，再用 full 获取消息项并核对两次读取的选择。summary 表示精简数据视图，不能当成自然语言工作总结。
3. [事件定义](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/src/main/codex/app-server/codex-app-server-notification-schema.ts#L28) 区分文本增量、消息结束和轮次结束。[日志转换](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/src/main/codex/structured/journal/codex-structured-journal-translation.ts#L207) 分开处理问题、消息项和轮次边界。出现错误和本轮结束也是两件事。
4. 手机通过 [agentSession.subscribe](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/mobile/src/session/native-chat/agent-session/mobile-structured-transcript-subscription.ts#L34) 接收主机事件。[读取接口](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/mobile/src/session/native-chat/agent-session/mobile-structured-agent-session-rpc.ts#L96) 区分 history 和 currentRequests。聊天历史里看得到的问题可能已经失效。

## 3. 手机决定如何回到原会话

- **登记**　[请求表](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/src/main/codex/structured/prompts/codex-prompt-registry.ts#L27) 区分 item/tool/requestUserInput、item/commandExecution/requestApproval 和 item/fileChange/requestApproval。主机保留原始 requestId，绑定[日志中的问题项](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/src/main/codex/structured/journal/codex-structured-journal-prompts.ts#L110)。
- **提交**　[手机界面](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/mobile/src/session/native-chat/input/prompts/use-mobile-structured-prompt-responses.ts#L137) 在当前请求状态未确认时暂停提交，检查渲染时的 itemId、expectedRevision 和答案。问题与审批分别走 agentSession.respondToQuestion 和 agentSession.respondToApproval。[主机 RPC](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/src/main/runtime/rpc/methods/structured-sessions/conversation/structured-agent-session-prompt-response.ts#L30) 根据 sessionId 找到处理会话的主机。
- **防止重复和过期**　[主机处理](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/src/main/native-chat/agent-session-wire/operations/structured-agent-session-turns-prompt.ts#L135) 核对当前 Agent、选项及版本，识别回执丢失后重复提交的相同选择。[Codex 适配器](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/src/main/codex/structured/prompts/codex-structured-prompt-ownership.ts#L216) 独占领取问题，持久化决定后再次核实会话、所有权、接管代次和领取状态。旧决定不能交给替换后的 Agent。
- **响应**　[回答组装](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/src/main/codex/structured/prompts/codex-structured-prompt-replies.ts#L99) 收齐多道题才一次回复，命令和文件审批提交 decision。写回前移除登记项，再由持有请求的连接调用 connection.respond(prompt.requestId, reply)。已保存却无法确认投递时，[主机记录未确认状态](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/src/main/native-chat/agent-session-wire/operations/structured-agent-session-turns-prompt.ts#L242)。保存、写回、观察到后续执行应分别呈现。
- **普通追问**　[手机发消息](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/mobile/src/session/native-chat/agent-session/mobile-structured-agent-session-send.ts#L68) 走 agentSession.send。[启动轮次](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/src/main/codex/structured/turns/codex-structured-turn-start.ts#L141) 携带 threadId 和 clientUserMessageId 并追踪回显。源码明确考虑 turn/start 进入活跃轮次的情况。

## 4. LongRun 可以复用什么

[Threads.swift](../../Sources/LongRunCodex/Threads.swift#L101) 已按已加载线程和来源筛选目标，通常只取最新一轮元数据，查关联回执时才读取 full。可对授权会话按需取正文，按环境实例、账号、工作区、线程、轮次和消息项去重。轮询间隔内可能结束多轮，需要从上次确认位置补读。线程卸载或分页不一致时标明缺口。只在确有最终回复时展示原文，不能把中途说明、失败或本轮结束判断成整项任务完成。

[Desktop.swift](../../Sources/LongRunCodex/Desktop.swift#L104) 给独立窗口提供[本机转接](../../Sources/LongRunCodex/Relay.swift#L32)，[CodexChannel](../../Sources/LongRunCodex/Protocol.swift#L32) 另建观察连接。同一后台可以有不同通信通道。本机 Relay 负责 WebSocket 与 Unix 套接字转接，和 Orca 的[跨网中继](https://github.com/stablyai/orca/blob/c63bd25e41f41c9193d79129d5db9c422f4fac29/cloud/README.md) 职责不同。

研究时的[双连接实验](feasibility.md#额度中断与回执)中，观察方能读回失败轮，却没收到写入方的错误与结束通知。后续[连接层](../../Sources/LongRunCodex/Protocol.swift)只在核实授权的隔离连接上启用问答与审批，日常观察连接继续只读。

| 候选路径 | 能力与代价 |
| --- | --- |
| 保留独立原版窗口，LongRun 只读 | 优先验证结果、提醒和历史补读。实时增量另验 |
| 原版窗口与手机共同回应 | 依赖官方支持的请求分发、唯一裁决及桌面同步。LongRun 内部加锁管不到窗口自身的写入 |
| LongRun 主持新建交互会话 | 可以借鉴 Orca，由单一主机处理两端决定。需承担生命周期、权限与恢复责任，属于产品范围变更，须另议 |
| 用户已有的日常原版窗口 | 仍需先证明能连接到正确的前台后台实例，不能由独立环境结果外推 |

沿用 [ADR-001](../decisions/ADR-001-codex-app-guard.md) 的原生审批和不干扰原则。建议按会话分别授权查看正文、追问、回答和审批。切号、撤销守护或环境重启后旧卡片失效。离线时标注最后同步时间，重连后先刷新待办。

## 5. 最小验证顺序（原研究计划）

后续已完成 [P1–P4 双连接隔离实验](codex-decisions.md)。以下保留原计划，实际覆盖范围和未验证项见实测记录。

1. 用本机隔离后台、虚构提供方和两个连接，记录双方能看到的增量、结束事件和历史。连续结束两轮、卸载线程、断线重连，核对漏轮、重复和最终原文。
2. 分别触发普通文字提问、结构化多题、命令审批和文件审批。核对两端拿到的请求标识、正文、可选动作及撤销事件。只有等待标记时只提示回电脑处理。
3. 若协议允许第二方响应，再用无副作用的模拟交互测试电脑先答、手机先答、并发异选、重复点击、写回后断线和重启。要求只接受一个有效结果，另一端同步关闭，旧答案不跨会话生效。
4. 单独验证下一轮发送。桌面存在草稿、排队消息或恰好开新轮时，无法排除误发就暂停。用消息回显核实投递，不能凭请求成功宣称续跑。

这些验证可以在建设手机应用与公网服务之前完成。
