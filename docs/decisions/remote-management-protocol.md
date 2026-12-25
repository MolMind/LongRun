# 移动端远程管理协议

2026 年 12 月 24 日 · Mac 主机内部协议 v0.1 · [隔离验证与复现](../verification/remote-management-validation.md)

Mac 持有 Codex 连接。远程端只能对主机已经收到、仍然有效的请求提交决定。当前已接入 `CodexChannel`，写回只在隔离验证环境启用。尚未开放手机界面、跨设备传输、日常 GUI 写入或自动审批。

## 从请求到写回

1. 主机设置 `observeRemotePrompt` 和 `observeRemoteReceipt`，调用 `configureRemoteManagement(sessionID:target:)`。每个连接仅绑定一个目标，核对隔离环境、后台实例、账号、工作目录、模型提供方、线程和可用连接。
2. 常规隔离测试在同一 App Server 用 `thread/resume` 加入明确授权的线程。加入完成前收到的请求暂存，确认归属后才通知。单独的已登录测试只绑定自己刚创建的临时线程。普通观察连接和日常只读连接没有此权限。
3. 主机从带原始 `id` 的请求登记 `RemotePrompt`，通过 `remotePrompts` 提供当前待办。单独看到等待标记不足以生成待办。领取可选，`claimRemotePrompt` 将处理权留给首个领取者，未领取时允许直接提交。
4. `respondToRemote` 校验动作，复查账号、原轮次、等待类型与连接。异步复查后再次核对当前账本。只有首次提交成功落盘才有一次写回机会。回复始终使用收到请求的连接以及原始 ID，绝不调用 `turn/start` 或向队列添加文本。
5. 主机分别记录传输结果、请求关闭和原轮次终态。连接失效时远程端清空待办，重新取得新连接的快照。电脑端仍可操作原请求。

## 请求与决定

| 来源 | 主机类型 | 允许的响应 |
| --- | --- | --- |
| `item/tool/requestUserInput` | `question` | 按每道题的 ID 一次提交完整 `answers` |
| `item/commandExecution/requestApproval` | `commandApproval` | 将 `approve / reject / cancel` 分别映射到 `accept / decline / cancel`，只保留服务端允许的单次选项 |
| `item/fileChange/requestApproval` | `fileApproval` | 同样的单次决定。缺少有效变更预览时只能拒绝或取消 |

例如，请求 ID 为数字 0 的问题与 ID 为字符串 `"0"` 的命令审批，各自的 JSON-RPC 回包如下。

```json
{"id":0,"result":{"answers":{"q1":{"answers":["Alpha"]},"q2":{"answers":["Beta"]}}}}
```

```json
{"id":"0","result":{"decision":"cancel"}}
```

- 每道题保留标题、题干、选项及说明。当前每题只允许一个非空答案，上限 16 KiB。固定选项必须匹配原标签。缺题、多题键、重复题号、密码题、明确的非阻塞问题和混合决定不进入写回路径。
- `request_user_input` 且 `isBlocking=true` 才会产生可写回的 `question`。`request_user_input_async` 是已经完成的异步消息，可能带有 `final_answer` 标记和 `questions` 字段。它不会产生待处理 RPC，请把选项保留在历史中，用户选择后用新的 `turn/start` 发送选择。异步问题本身不能计作总结。
- 不转发网络授权、附加权限、整段会话授权或策略修改。命令须能核对工作目录。文件预览来自同一轮次与项目的 `item/started` 或 `item/fileChange/patchUpdated`，核对路径与移动目标。预览变化使旧领取失效。已登录的临时测试禁用允许操作。
- 远程动作只提交 `id`（操作 UUID）、`claimantID`、`sessionID`、`threadID`、`turnID`、`promptID`、`expectedRevision`、`decision` 和 `submittedAt`。主机从登记项取得真实的 `requestID`、`itemID` 和目标。版本绑定连接代次、会话、目标、请求类型、原始参数和预览。客户端时间不参与裁决。

## 如何解读回执

| 状态 | 可确认的事实 |
| --- | --- |
| `pending`、`claimed` | 本连接收到请求，尚未写回。领取只约束 LongRun 内的操作 |
| `committed` | 本地主机已持久化操作标记。缺少 `deliveredAt` 时投递仍不确定，禁止补发 |
| `delivered` | 传输写入返回，尚无原轮次完成证据 |
| `observed` | 已有传输回执，且同一线程的原轮次已完成 |
| `resolved` | 原请求被其他途径关闭、已失效，或原轮次失败、中断。停止接受新动作 |

`serverRequest/resolved` 也可能由清理触发，通知里没有获胜客户端身份。只记录请求关闭的时间和来源 `codex`，不推断是电脑还是远程端操作。原轮次完成和传输返回可能乱序，分别记录 `observedAt` 和 `deliveredAt`。即使两者都有，也不能由此证明服务端采用了哪一端的答案。参见 [Codex App Server 审批协议](https://learn.chatgpt.com/docs/app-server#approvals)。

## 普通追问

普通追问使用新的 `clientUserMessageId` 和新的 `turn/start`。LongRun 只有在会话归属、当前轮次、队列为空和后台连接仍然有效时才允许发起。它不能把追问伪装成原问题的答案，也不能把 `turn/steer` 用于已经结束的轮次。当前生产界面还没有把这个能力开放给手机端。

## 重试和重连

- 同操作、同范围、同领取者、同版本和同决定返回 `duplicate`。复用操作 ID 更改内容会被拒绝。已关闭或已提交的请求换用新操作 ID 只返回 `alreadyResolved`。不同领取者不会从这份回执取得原答案。
- 每个目标用独占文件锁保护账本。以只限当前用户读取的文件原子替换检查点。只保留非待办项的定位信息、版本、状态、时间、操作 ID 与核对摘要。题目、选项、命令、补丁、回答和领取者原文都不落入检查点。存储失败时关闭远程写回能力。
- 待办和领取权随连接失效。原服务器仍有待办时，必须在新连接上实际收到重放，分配新 `promptID` 和版本。已提交的请求即使重放也不能再次应答。任何不确定的写回都不自动重发。
- 重连时用 `thread/turns/list` 的 `itemsView: notLoaded` 按页核对未确认操作的原轮次。没有确切记录就保持未确认。临时线程没有这段历史，依靠本连接的轮次通知，不承诺跨进程恢复。
- 主动取消订阅、线程关闭或归档、账号变化、连接关闭和归属复查失败会撤销本地绑定。不会为此中断原轮次或关闭原版应用。

## 实现位置

[协议与账本](../../Sources/LongRunCore/Remote.swift) · [连接收发](../../Sources/LongRunCodex/Protocol.swift) · [绑定核对](../../Sources/LongRunCodex/RemoteScope.swift) · [请求解析](../../Sources/LongRunCodex/RemoteWire.swift) · [会话与检查点](../../Sources/LongRunCodex/RemoteSession.swift) · [原版桌面边界](../verification/shared-codex.md)
