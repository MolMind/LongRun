# LongRun 跨设备首版开发拆分与阶段验收

2026-12-24 · 计划稿 · 不进行开发

本稿基于[首版设备配对与云端中继实施方案](cross-device-v1-implementation.md)，将工作拆分为 Mac 端、Relay、手机端和共享协议四条工作流。本稿已合并[首版跨设备开发拆分方案评审](cross-device-v1-plan-review.md)中的 P0/P1 风险、跨稿一致性规则和阶段验收证据矩阵。它只定义依赖和验收，不授权开始实现。

## 1. 首版交付边界

首版交付一个只允许来源 Mac 写入的跨设备守护闭环：

```text
Mac 生成邀请
    ↓
手机完成配对
    ↓
Mac 和手机通过 Relay 认证连接
    ↓
手机看到设备、Codex 和会话状态
    ↓
手机提交在线决策
    ↓
来源 Mac 核对并写回 Codex
    ↓
状态和回执返回手机
```

首版不交付：

- 跨 Mac 自动接管
- Codex 授权转移
- 离线自动执行
- Relay 执行 Codex
- 完整会话内容同步
- 工具、测试、文件和终端详情

## 2. 工作流总览

| 工作流 | 主要责任 | 依赖 |
|---|---|---|
| 共享协议 | 帧、版本、状态、回执、错误和能力协商 | 产品边界确认 |
| Mac 端 | 密钥、配对、Codex 会话、状态发布、决策写回 | 共享协议、Relay 合同 |
| Relay | 认证、配对关系、路由、队列、撤销和推送触发 | 共享协议、部署安全边界 |
| 手机端 | 配对 UI、设备/Codex/会话层级、状态、决策和回执 | 共享协议、Relay 可用环境 |

建议依赖方向固定为：

```text
产品决策
   ↓
阶段 0A：共享协议与测试向量
   ↓
阶段 0B：Mac 本地闭环
   ↓
阶段 1：Mac ↔ Relay 测试桩
   ↓
阶段 2：真实 Relay 认证与路由
   ↓
阶段 3：手机只读状态
   ↓
阶段 4：在线决策与回执
   ↓
阶段 5：账号目录与发布复核
```

手机端不能先于协议和 Mac 的本地决策账本进入远程写入开发。Relay 不能先于设备身份、撤销版本和路由合同进入公网部署。

## 2.1 P0/P1 风险与统一接口边界

以下内容是进入实现前的阻断条件，不是可选优化。

### P0-1 共享协议必须是单一可发布合同

阶段 0A 必须交付版本化 schema、错误码、状态转移、canonical serialization、签名输入、时间格式、最大时钟偏差、必填字段、未知字段规则和跨端测试 fixture。Mac、Relay 和手机对同一 fixture 必须产生一致的签名摘要、错误码和回执状态。

### P0-2 解除 Mac 与 Relay 的循环依赖

M-02 不得直接等待真实 Relay。阶段 0B 和阶段 1 使用正式协议测试桩完成邀请、批准、撤销、快照和路由响应。真实 Relay 在阶段 2 使用 Mac 协议客户端进行集成验收，手机可以在阶段 0A 使用 fixture 做纯 UI 验证。

### P0-3 固定来源 Mac 的写回授权

远程写回能力必须绑定 `sourceDeviceId`、`sourceCodexInstanceId`、`pairingId`、授权版本和短期写回句柄。手机不能自行选择来源 Mac，Relay 不能签发 Codex 写回权，Mac 必须在本地会话、授权版本和撤销版本复查后才可写回。

### P0-4 固定 `observed` 证据

协议必须分别定义 `codexAccepted`、`requestResolved`、`turnCompleted` 和 `observed` 的证据，关联 `operationId`、`requestId`、`turnId` 和会话版本。写回成功但事件丢失、事件先到、桌面端先处理、轮次失败和连接崩溃均必须进入可解释状态，不能把 `codexAccepted` 显示为已完成。

### P0-5 撤销与提交采用同一串行裁决点

Mac 必须按“读取授权版本、校验提交、在持久化事务中消费操作和版本、再写回 Codex”的顺序处理。撤销后无法确认最新版本时关闭远程写入。已经交给 Codex 的请求只能显示在途或 `unknown`，不能声称已撤回。

### P0-6 配对目标与 LongRun 根身份闭合

邀请先绑定来源 Mac。手机提交公钥后，Mac 批准并绑定目标手机。设备公钥不能单独证明租户归属，必须定义 `tenantId` 的建立、用户会话或服务端租户令牌、根身份撤销和从其他已批准设备撤销手机的流程。

### P0-7 三端使用同一机器可验证路由键

Relay 至少核对 `tenantId`、`pairingId`、来源设备、目标设备和目标会话。`codexInstanceId`、`sessionId` 和 `requestId` 由来源 Mac 再次核对。路由字段顺序、规范化和签名输入进入共享 fixture。缺少必要目标时返回 `targetRequired`，不得按标题、邮箱或最近活动猜测。

### P0-8 统一回执状态和队列语义

进展状态固定为：

```text
submitted → relayed → hostReceived → validated → codexAccepted → observed
```

`expired`、`stale`、`rejected`、`revoked`、`offline`、`conflict` 和 `unknown` 是终止或待核实状态，`unknown` 不得自动回到 `submitted`。Relay 只保存有界状态事件、回执元数据和通知，不保存离线可执行操作正文。

### P0-9 明确三层权威

- Relay 负责连接准入、配对关系、撤销传播和消息路由。
- Mac 负责会话归属、Codex 写回资格和操作账本。
- Codex 负责接受请求和产生后续会话结果。

Relay 的撤销版本或租约不能单独授予写回权。Mac 无法确认最新撤销状态时必须停写。

### P1 工程边界

阶段 0A 还必须冻结最大帧大小、快照大小、事件队列上限、订阅上限、心跳超时、重连退避、服务端限流、推送去重、灾备恢复、密钥轮换、卸载、系统安全存储不可用、未知字段和能力协商规则。旧版本无法安全降级时只能保留只读。

## 3. 共享协议工作流

### P-01 协议数据模型

定义并冻结：

- `tenantId`
- `deviceId`
- `codexInstanceId`
- `sessionId`
- `turnId`
- `requestId`
- `pairingId`
- `pairingVersion`
- `revocationVersion`
- `connectionGeneration`
- `snapshotVersion`
- `sequence`
- `operationId`
- `expectedRevision`

验收：同名会话、同账号多设备和多 Codex 实例不会发生 ID 冲突。

### P-02 帧合同

定义：

- `device.hello`
- `device.challenge`
- `device.proof`
- `device.accepted`
- `pairing.invite.created`
- `pairing.invite.accept`
- `pairing.bound`
- `pairing.revoked`
- `session.snapshot`
- `session.event`
- `decision.submit`
- `decision.receipt`
- `sync.request`
- `sync.resyncRequired`
- `device.capabilities`

验收：未知类型安全拒绝或忽略，未知字段不会传给 Codex，所有写操作具备明确错误码。

### P-03 回执和幂等合同

冻结：

```text
submitted → relayed → hostReceived → validated → codexAccepted → observed
```

以及：

```text
stale / expired / revoked / rejected / unknown / offline / conflict
```

验收：相同 `operationId` 同内容返回原回执。相同 ID 改内容、改目标或改授权范围返回 `conflict`，不得再次写入 Codex。

### P-04 测试向量

建立不依赖 UI 的测试向量：

- 配对成功、过期、重复消费和错误范围
- 撤销与连接、重连和提交并发
- 快照缺口、序列回退和连接代次变化
- 旧操作、重复操作、改意图操作
- Relay 重启和队列溢出
- 来源 Mac 离线时拒绝写入

验收：Mac、Relay 和手机使用同一组输入时得到同一结果。

### P-05 统一帧封套和接口字段

所有跨端帧使用同一封套。字段含义和签名顺序必须进入 schema 与测试 fixture。

| 字段 | 必填 | 发送方 | 约束 |
|---|---:|---|---|
| `protocol` | 是 | 三端 | 协议主版本 |
| `schemaVersion` | 是 | 三端 | 帧结构版本 |
| `type` | 是 | 三端 | 已注册的帧类型 |
| `messageId` | 是 | 三端 | 单帧唯一 ID，防止重复应用 |
| `tenantId` | 是 | Relay/设备 | 租户边界，不能由手机任意填写 |
| `sourceDeviceId` | 是 | 发送设备 | 由认证身份绑定 |
| `targetDeviceId` | 条件必填 | 手机/Relay | 写入和定向读取必须提供 |
| `pairingId` | 条件必填 | 三端 | 配对关系绑定 |
| `connectionGeneration` | 是 | Relay/设备 | 旧连接帧拒绝 |
| `sequence` | 是 | 设备 | 单连接单调递增 |
| `sentAt` / `expiresAt` | 是 | 三端 | RFC 3339 UTC，检查时钟偏差 |
| `payload` | 是 | 三端 | 只允许该 `type` 的字段 |
| `signature` | 条件必填 | 设备 | 覆盖规范化封套和 payload |

Relay 可返回的公共错误字段为 `code`、`retryable`、`reason`、`serverTime`、`currentGeneration` 和 `resyncRequired`。错误不得携带 Codex 凭证、完整会话正文或未授权目标信息。

### P-06 三端业务帧字段

#### Mac → Relay / 手机的状态帧

`session.snapshot` 至少包含 `deviceId`、`codexInstanceId`、`sessionId`、`snapshotVersion`、`state`、`result`、`pendingDecision`、`lastSyncedAt` 和 `sourceRevision`。`pendingDecision` 需要包含 `requestId`、`turnId`、`kind`、可展示的问题或选项、`revision`、`expiresAt` 和允许的 `scopes`。

`session.event` 至少包含 `baseSnapshotVersion`、`nextSnapshotVersion`、`sequence`、`eventId`、`eventType` 和与 `operationId`、`requestId`、`turnId` 的关联字段。事件不能包含工具调用、文件变化、测试明细或终端输出。

#### 手机 → Relay → Mac 的决策帧

`decision.submit` 至少包含 `operationId`、`pairingId`、`sourceDeviceId`、`targetDeviceId`、`codexInstanceId`、`sessionId`、`turnId`、`requestId`、`expectedRevision`、`action`、`normalizedAnswer`、`clientSnapshotVersion` 和 `clientConnectionGeneration`。手机不能省略目标字段，也不能把 `sourceDeviceId` 改成另一台 Mac。

#### Mac → Relay → 手机的回执帧

`decision.receipt` 至少包含 `operationId`、`state`、`sourceDeviceId`、`codexInstanceId`、`sessionId`、`requestId`、`receiptVersion`、`observedEvidence`、`errorCode` 和 `updatedAt`。`observedEvidence` 只有在 Mac 观察到关联会话状态后才能存在，`codexAccepted` 不能填充该字段。

#### 连接、配对和同步帧

| 帧 | 关键字段 | 发送方 | 接收方的责任 |
|---|---|---|---|
| `device.hello` | `deviceId`、公钥指纹、`tenantId`、能力列表、`lastRevocationVersion` | Mac/手机 | Relay 绑定认证身份，不信任客户端自报租户 |
| `device.challenge` | `nonce`、候选 `connectionGeneration`、`expiresAt`、签名算法 | Relay | 设备签名挑战，超时即失效 |
| `device.proof` | `nonce`、签名、`pairingId`、`pairingVersion` | Mac/手机 | Relay 验证公钥、配对和撤销版本 |
| `pairing.invite.created` | `inviteId`、来源设备、公钥、范围、`expiresAt` | Mac | Relay 保存一次性邀请，不预绑定未知手机 |
| `pairing.invite.accept` | `inviteId`、手机公钥、nonce、请求范围 | 手机 | Mac 展示请求并明确批准 |
| `pairing.bound` | `pairingId`、双方设备、公钥摘要、授权范围、`bindingHash` | Relay/Mac | 手机仅在收到后显示已配对 |
| `pairing.revoked` | `pairingId`、`revocationVersion`、原因、`effectiveAt` | Mac/Relay | 双方清除恢复资格和待发送元数据 |
| `sync.request` | 设备、`lastSnapshotVersion`、`lastSequence`、`lastConnectionGeneration` | 手机 | Mac 返回完整快照或连续增量 |
| `sync.resyncRequired` | 原因、当前快照版本、当前代次 | Relay/Mac | 手机丢弃不可连续应用的增量 |

Mac 端的本地接口还必须把 Codex 结果映射为 `codexAccepted`、`requestResolved`、`turnCompleted` 或 `unknown`，不能直接把底层 JSON-RPC 成功值暴露给手机。手机端只消费这些稳定语义，Relay 不解释 payload。

### P-07 状态转移合同

#### 配对状态

```text
unpaired
  → inviteCreated
  → phonePresented
  → approvalPending
  → bound
  → revoked
```

允许的转移只有顺序中的相邻转移。过期邀请进入 `expired`，重复消费、范围升级或错误来源进入 `rejected`。`revoked` 不能回到 `bound`，重新配对必须创建新的 `pairingId`。

#### 连接状态

```text
connecting → authenticated → syncing → ready
                                  ↘ resyncRequired
ready → stale → resyncing → ready
ready → offline
任意状态 → revoked
```

只有 `ready` 且撤销版本新鲜时允许提交决策。`offline`、`stale`、`resyncing` 和 `resyncRequired` 只能查看最后状态，不能创建远程写入。

#### 会话状态

```text
unknown → idle → running
running → waitingForDecision
running → waitingForApproval
waitingForDecision → running | completed | failed | unknown
waitingForApproval → running | completed | failed | unknown
running → completed | failed | unknown
```

手机只能显示 Mac 已发布的会话状态。它不能根据超时、推送到达或本地草稿自行把会话改成 `completed`。

#### 决策回执状态

```text
submitted → relayed → hostReceived → validated → codexAccepted → observed
```

`expired`、`stale`、`revoked`、`rejected`、`conflict`、`offline` 和 `unknown` 是终止或待核实状态。终止状态不能自动重试成新的 `operationId`，`unknown` 只能引导用户重新查看会话。

### P-08 阶段验收样例格式

每个验收样例采用“前置、动作、预期、证据”四段，不能只记录“界面看起来正确”。

**样例 A，配对重复消费**

- 前置：邀请未过期，`inviteId` 尚未消费。
- 动作：两台手机并发提交同一邀请。
- 预期：一个请求进入 `phonePresented`，另一个返回 `conflict`，只创建一个 `pairingId`。
- 证据：Relay 事务日志、两端回执和配对关系数据库快照。

**样例 B，事件缺口**

- 前置：手机本地版本为 7，收到 `baseSnapshotVersion=9` 的事件。
- 动作：手机尝试应用事件。
- 预期：拒绝增量，发送 `sync.request`，等待完整快照，不显示新的完成状态。
- 证据：客户端状态日志和快照版本连续性记录。

**样例 C，撤销与提交并发**

- 前置：手机持有 `revocationVersion=4`，Mac 正准备处理 `operationId=op_1`。
- 动作：同时提交撤销并提交决策。
- 预期：按 Mac 的持久化顺序只产生一个可解释结果。撤销先提交时返回 `revoked`，写回前撤销无法确认时关闭写回。
- 证据：授权版本、账本事务、Codex 写回记录和最终回执。

**样例 D，Codex 接受但没有后续事件**

- 前置：Mac 已收到 Codex 接受结果，但连接在后续状态事件前断开。
- 动作：手机读取回执。
- 预期：显示 `codexAccepted` 或 `unknown`，不显示 `observed`，不自动重试。
- 证据：Codex 接受记录、连接断开记录和手机显示状态。

**样例 E，来源 Mac 离线**

- 前置：手机保留旧快照，来源 Mac 已离线。
- 动作：手机打开待处理事项并尝试提交。
- 预期：只显示最后同步时间，提交返回 `offline`，不创建可执行的离线队列项。
- 证据：Relay 路由日志、Mac 无写回记录和手机本地草稿状态。

## 4. Mac 端开发任务

### M-01 本地设备身份

- 在系统安全存储创建和读取设备密钥。
- 区分密钥协商和签名用途。
- 保存设备 ID、设备显示名和密钥版本。
- 设备私钥不进入 LongRun 普通文件、日志或 Relay。

依赖：P-01、P-02。

验收：重启后设备 ID 和密钥保持，删除本地密钥后必须重新配对，日志不出现私钥。

### M-02 配对邀请

- 生成短期一次性邀请。
- 绑定来源设备、公钥、Relay 地址、范围和过期时间。
- 显示手机请求的权限范围。
- 需要用户明确批准后才发送绑定确认。阶段 0B 和阶段 1 先通过协议测试桩完成，不等待公网 Relay。

依赖：M-01、P-02、协议测试桩。

验收：邀请过期、重复使用、错误设备和范围升级都被拒绝。

### M-03 配对撤销

- 持久化递增 `revocationVersion`。
- 关闭连接和清除恢复资格。
- 清除未送达操作和推送注册。
- 使旧连接、旧票据和旧操作失效。

依赖：M-01、Relay R-03、P-03。

验收：撤销先于并发提交时不写回。撤销后重连失败。已交给 Codex 的操作进入在途或未知，不虚构撤回。

### M-04 会话来源绑定

- 守护绑定保存 `deviceId` 和 `codexInstanceId`。
- 会话只允许来源 Mac 发布权威状态。
- 其他设备请求只能读取授权范围内的状态。
- 来源 Mac 离线时停止远程写入。

依赖：现有 Codex 守护绑定、P-01。

验收：同名会话不能误合并。其他 Mac 不能自动成为写入主机。

### M-05 状态快照和增量

- 将现有守护状态映射为 `SessionSnapshot`。
- 只发布手机产品范围允许的结果和待处理决策。
- 维护快照版本、事件序列和连接代次。
- 缺口时返回完整快照。

依赖：M-04、Relay R-04、P-02。

验收：手机首次连接得到完整快照。事件丢失、重复或乱序时不会错误合并。

### M-06 远程决策账本

- 复用现有远程管理账本的版本、领取和操作 ID 机制。
- 绑定配对、设备、来源 Mac、Codex 实例、会话、轮次和请求版本。
- 账本写入失败时关闭远程写回。
- 不确定回执不自动重试。

依赖：现有 `Remote.swift`、P-03。

验收：重复提交只返回原回执。修改答案、目标或版本被拒绝。

### M-07 Codex 写回和观察

- 仅使用原始来源连接写回。
- 分离 `codexAccepted` 和 `observed`。
- 结构化回答和普通追问使用不同路径。
- 处理连接断开、原请求关闭和轮次失败。

依赖：M-06、现有 Codex App Server 接入。

验收：手机不能将普通追问伪装成审批答案。无法观察后续状态时显示 `unknown`。

### M-08 Mac 本地验收

- 当前桌面焦点、草稿和会话生命周期不受远程只读连接影响。
- 远程拒绝审批不会重复关闭桌面请求。
- 撤销不会关闭用户的原版 Codex 应用。
- 账号切换后旧会话卡片失效。

依赖：M-01 至 M-07、独立桌面测试环境。

## 5. Relay 开发任务

### R-01 Relay 身份和存储

- 保存设备公钥、配对关系、授权范围、配对版本和撤销版本。
- 保存连接代次和在线状态。
- 使用最小数据库权限。
- 设备密钥只保存公钥。

依赖：P-01、P-02。

验收：数据库导出不包含 Codex 凭证、私钥或完整会话正文。

### R-02 配对票据服务

- 生成和校验一次性邀请引用。
- 限制有效期、消费次数和失败频率。
- 原子创建 `pairingId`。
- 防止只凭 `deviceId` 建立连接。

依赖：R-01、M-02 协议客户端、P-02。手机配对页面不是建立 Relay 票据服务的前置依赖。

验收：并发消费同一邀请只有一次成功。过期和撤销邀请不能重用。

### R-03 撤销和连接管理

- 撤销版本单调递增。
- 关闭受影响连接。
- 清除恢复授权、未送达操作和推送注册。
- 旧连接代次和旧配对版本统一拒绝。

依赖：R-01、P-03。

验收：撤销消息丢失时，下一次帧校验仍能拒绝旧权限。

### R-04 路由和快照队列

- 按完整目标键路由。
- 不按标题、邮箱或机器名猜测目标。
- 保存有界的状态事件。
- 队列缺口统一返回 `resyncRequired`。
- 不自动排队可执行决策。

依赖：P-02、M-05。

验收：多台 Mac 同时在线时消息不串台。Relay 重启后不重放可执行操作。

### R-05 认证长连接

- TLS WebSocket。
- 首帧超时、心跳、连接代次和限流。
- 验证签名挑战和授权范围。
- 只转发经过认证的帧。

依赖：R-01、P-02。

验收：伪造设备、旧 nonce、旧代次、缺少目标和超限流量均被拒绝。

### R-06 推送触发

- 只发送非敏感摘要。
- 推送注册绑定配对关系和撤销版本。
- 撤销后迟到推送不能带可执行决定。

依赖：R-03、手机通知模块。

## 6. 手机端开发任务

### S-01 本地设备身份和配对 UI

- 生成手机设备密钥。
- 扫码或输入短码。
- 显示 Mac 名称、公钥短指纹和授权范围。
- 显示 Mac 批准结果和失败原因。

依赖：P-02、R-02、M-02 协议客户端和测试桩。

验收：用户可以识别目标 Mac 和权限范围，不能在未批准时显示已配对。

### S-02 设备和 Codex 层级

实现：

```text
全部设备
└── Codex 实例
    └── 守护会话
```

显示设备在线状态、Codex 名称、会话状态和最后同步时间。

依赖：P-01、M-05、R-04。

验收：同名会话按设备和 Codex 实例分开，聚合入口不会改变来源归属。

### S-03 快照和重连

- 保存每台设备的连接代次和快照版本。
- 先认证，再快照，再增量，再允许操作。
- 版本缺口时替换快照。
- 离线只显示最后同步状态。

依赖：P-02、R-04、M-05。

验收：断网、重连、Relay 重启和事件缺口不会产生错误状态或旧待办。

### S-04 结果和完成状态

只展示：

- 会话状态
- Agent 结果说明
- 本轮结束
- 异常
- 等待决定
- 等待审批
- 额度暂停
- 最后同步时间

依赖：手机产品决策稿、M-05。

验收：不显示工具调用、测试、文件和终端细节，不自行生成完成百分比。

### S-05 待处理和决策

- 显示有效问题、选项和过期时间。
- 提交 `operationId`、目标和版本。
- 显示真实回执状态。
- `unknown`、`stale`、`revoked` 时禁止自动重试。
- 结构化问题、审批和普通追问分开呈现。

依赖：M-06、M-07、R-04、P-03。

验收：离线不能提交。重复点击不重复写回。来源 Mac 离线时操作被拒绝。

### S-06 账号目录

- 展示同步来的非敏感账号记录。
- 标记是否需要在本机登录。
- 不显示已授权，除非 B 本机完成官方登录并由 Mac 核实。
- 不保存或接收 Codex 凭证。

依赖：账号目录协议、R-04。

验收：A 的账号可以出现在 B，但 B 不能因此取得 A 的 Codex 授权。

## 7. 阶段计划

### 阶段 0A · 合同冻结

交付：

- P-01 至 P-04
- 错误码表
- 测试向量
- 威胁模型和隐私字段清单

验收：三端可以使用同一协议样例，产品范围和首版排除项没有冲突。

阻断：协议中仍有跨 Mac 自动接管、离线自动执行或 Codex 授权转移描述，或三端无法对同一 fixture 产生一致结果。

### 阶段 0B · Mac 本地闭环

交付：

- M-01、M-04、M-06、M-07
- 本地设备密钥
- 来源 Mac 固定归属
- 本机决策账本

验收：不经过 Relay，Mac 能在隔离环境中完成状态、决策、幂等和未知回执测试。

阻断：账本异常仍允许写回、普通追问与审批路径混用、日常 Codex 受到焦点或草稿影响。

### 阶段 1 · Mac ↔ Relay 测试桩

交付：

- 配对、批准、撤销、快照和路由的正式协议测试桩
- Mac 协议客户端
- 断线、重连、事件缺口和旧连接模拟

验收：不依赖公网 Relay，Mac 能通过测试桩完成配对、撤销、重同步和安全失败。手机可以使用同一测试桩或 fixture 验证只读状态。

阻断：测试桩与共享协议不一致、旧连接可以继续写入、撤销或事件缺口没有可解释结果。

### 阶段 2 · Relay 认证和路由

交付：

- R-01 至 R-05
- 配对邀请服务
- 撤销版本和连接代次
- 只读快照路由

验收：两台测试 Mac 和一个测试手机可以通过真实 Relay 配对、撤销、重连和同步只读状态。Relay 重启、数据库只读、数据库延迟、队列溢出、旧连接和旧撤销版本均进入安全失败。

阻断：旧连接仍能读写、Relay 保存凭证、路由可以按标题猜测目标、队列会自动重放操作。

### 阶段 3 · 手机只读体验

交付：

- S-01 至 S-04
- 设备 → Codex → 会话层级
- 快照、增量和离线状态

验收：一部手机能查看多台测试 Mac，不显示未授权会话，不显示细节型开发信息。

阻断：同名会话串台、离线状态被显示为在线、事件缺口导致错误完成状态。

### 阶段 4 · 在线决策闭环

交付：

- R-06
- S-05
- M-05 至 M-07 的跨设备适配

验收：手机在线回答来源 Mac 的问题，Mac 核对后写回，手机收到 `observed`。重复、过期、撤销、断线和来源离线均保持安全失败。

阻断：手机可以离线自动提交、`unknown` 自动重试、来源 Mac 之外的主机写入、无法区分已接受与已观察。

### 阶段 5 · 账号目录和发布复核

交付：

- S-06
- 账号目录同步
- 隐私、日志、撤销和升级复核

验收：账号记录能跨设备同步，但凭证永不进入 Relay 或手机。旧版本只读降级，撤销可以覆盖推送和重连。

阻断：账号目录授予 Codex 授权、日志出现凭证、旧版本绕过撤销或旧操作。

## 8. 阶段验收证据矩阵

每个阶段必须保留可复核的测试输出、协议版本和环境信息。任一端无法提供证据时，不能用另一端的 UI 演示替代。

| 阶段 | 必须证明的接口边界 | 最低证据 | 失败时的产品状态 |
|---|---|---|---|
| 0A | 三端对 schema、签名、路由键和回执状态理解一致 | 共享 fixture、跨语言摘要、拒绝例和重放例 | 不发布客户端，保持设计阶段 |
| 0B | Mac 本地账本是 Codex 写回前的唯一裁决点 | 隔离 Codex 测试日志、操作账本、崩溃恢复记录 | 本机和远程写回均关闭 |
| 1 | 测试桩能模拟配对、撤销、快照和断线 | Mac 客户端协议测试、状态转移记录 | 只允许本地状态观察 |
| 2 | Relay 只认证和路由，不执行和重放操作 | 双 Mac 与手机集成日志、旧连接拒绝、故障注入报告 | Relay 不开放公网，客户端只读 |
| 3 | 手机只显示授权设备的最新快照 | 缓存清除恢复、版本缺口、未授权过滤自动化报告 | 隐藏决策入口，只显示离线状态 |
| 4 | 来源 Mac 单写入、撤销和幂等有效 | 并发提交、桌面先处理、断线、`unknown` 和回执关联报告 | 关闭远程写入，保留只读 |
| 5 | 账号目录与 Codex 授权完全分离 | 字段白名单、删除传播、撤销传播、日志扫描 | 不发布账号目录功能 |

阶段 2 还必须验证 Relay 重启、数据库只读、数据库延迟、队列溢出、旧连接和旧撤销版本。阶段 4 还必须验证同一手机重复点击、两个手机并发点击、桌面端先处理、来源 Mac 离线、账号切换和会话失效。

### 各阶段最小验收样例

| 阶段 | 样例 | 操作 | 必须观察到的结果 |
|---|---|---|---|
| 0A | `fixture-signature-01` | 三端处理同一 `decision.submit` fixture | 签名摘要、错误码和规范化内容完全一致 |
| 0B | `mac-ledger-crash-01` | 在落账后、Codex 写回前强制终止 Mac | 重启后不自动重发，原操作进入可核实状态，写回资格按账本恢复结果决定 |
| 1 | `stub-revoke-submit-01` | 测试桩同时发送撤销和提交 | Mac 按持久化顺序给出唯一回执，旧连接不能继续写入 |
| 2 | `relay-restart-01` | Relay 在增量同步和决策传输中重启 | 客户端收到 `resyncRequired` 或安全失败，不重放可执行操作 |
| 3 | `phone-cache-reset-01` | 清除手机缓存后重新连接两台 Mac | 先得到授权设备快照，不出现未授权会话，不显示可提交控件直到状态为 `ready` |
| 4 | `desktop-first-01` | 桌面端先处理请求，手机随后提交旧版本 | 手机收到 `stale` 或 `rejected`，不产生第二次 Codex 写回 |
| 5 | `catalog-revoke-01` | 撤销设备并删除账号目录记录 | 所有手机移除入口，Codex 本地登录状态不被 Relay 或手机接管 |

## 9. 跨稿一致性规则

主计划、实施方案、协议设计和产品决策稿必须保持以下规则一致：

- 配对邀请不预绑定未知手机，手机提交公钥后由 Mac 明确批准。
- Relay 不执行 Codex，不持有 Codex 凭证，不保存完整会话正文和离线可执行操作。
- 手机状态索引始终使用 `(deviceId, codexInstanceId, sessionId)`，不得按标题、邮箱或账号合并。
- 回执必须区分 `codexAccepted` 与 `observed`，只有 `observed` 才能显示已处理或已继续。
- 同一会话固定来源 Mac，租约过期不产生跨 Mac 自动接管权。
- 账号目录只同步非敏感元数据，不能转移 Codex 登录授权。
- 能力协商失败、撤销状态不新鲜、账本异常或事件缺口时自动降级为只读。

## 10. 总体发布门槛

首版同时满足以下条件才可考虑发布：

- 配对邀请一次性消费，撤销覆盖连接、重连和在途操作。
- 设备密钥和关键操作使用正确的密钥用途。
- Relay 不持有 Codex 凭证，不执行 Codex。
- 所有状态按设备、Codex 实例和会话隔离。
- 离线不自动提交可执行操作。
- `operationId` 去重记录可持久化，账本异常时禁用写入。
- 会话固定来源 Mac，不支持跨 Mac 自动接管。
- 手机只在 `observed` 时显示已处理或已继续。
- 日常 Codex 的焦点、草稿、窗口和客户端生命周期验收通过。
- 账号目录同步不包含或转移 Codex 授权。

本稿不授权开发、部署、真实账号测试或公开发布。阶段开始前需要单独确认实现授权和测试环境。Mac、Relay 和手机三端必须共同完成安全验收，任一端未通过时只能开放只读。
