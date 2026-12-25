# LongRun 跨设备协议设计稿

2026-12-24 · 设计讨论稿 · P0 风险已合并 · 不进行开发

本稿把[跨设备守护架构与 Codex 账号边界](cross-device-architecture.md)进一步具体化。目标是先确定设备配对、离线重连和多设备状态同步的协议约定，再决定实现方式。

> [安全评审与待决事项](cross-device-protocol-review.md) 覆盖撤销、离线幂等和多机租约。原有规则尚待修订。

## 1. 协议目标

协议需要保证以下事情：

- 手机能确认自己连接的是用户批准的 Mac。
- Mac 能确认手机属于同一个 LongRun 用户和配对关系。
- Relay 不能代替 Mac 执行 Codex 操作。
- 断线重连不会重复执行旧操作。
- 旧设备、旧连接和旧决策不能影响新状态。
- 多台 Mac 可以同时在线，状态不会互相覆盖。
- 同一会话的写入操作只有一个有效提交者。
- 手机看到的结果始终标明来源设备和 Codex 实例。
- 账号列表可以同步，Codex 登录授权不会同步。

协议传输可以使用 WebSocket over TLS。帧内容采用版本化 JSON，后续可替换为二进制编码，但字段语义保持不变。

## 2. 标识和密钥

### 设备层级

```text
tenantID
└── deviceID
    └── codexInstanceID
        └── sessionID
            └── turnID
                └── requestID
```

- `tenantID` 表示 LongRun 用户或工作区边界。
- `deviceID` 是 Mac 或手机的稳定设备标识。
- `codexInstanceID` 表示一台设备上的具体 Codex 接入实例。
- `sessionID` 使用 Codex 线程 ID 的 LongRun 封装标识，不按标题寻址。
- `turnID` 和 `requestID` 只在 Mac 端确认后用于写回 Codex。

每台设备首次安装生成两类密钥。X25519 只用于密钥协商，签名密钥只用于设备身份和关键操作签名。私钥只保存在系统安全存储中，不能上传 Relay。Relay 保存公钥、设备状态、配对关系、授权版本和撤销版本。业务帧还必须绑定双方身份、授权范围、连接代次、目标和序列号，不能只依赖 TLS 或 bindingHash。

`deviceID` 不应直接由邮箱、机器名或序列号计算，避免把账号身份暴露在路由和日志中。Relay 日志使用不可逆的短摘要，完整设备指纹不写入普通日志。

## 3. 配对协议

### 3.1 配对状态

```text
unpaired
  ↓ Mac 创建邀请
invite_created
  ↓ 手机提交邀请
phone_presented
  ↓ 双方完成密钥确认
bound
  ↓ 任一端撤销
revoked
```

`revoked` 不能回到 `bound`。重新配对必须生成新的邀请和新的配对关系版本。

### 3.2 配对消息

#### Mac 创建邀请

```json
{
  "type": "pairing.invite.created",
  "protocol": 1,
  "inviteId": "invite_...",
  "deviceId": "device_...",
  "devicePublicKey": "base64url",
  "pairingVersion": 1,
  "expiresAt": "2026-12-24T12:00:00Z",
  "scopes": ["session.read", "decision.submit"],
  "displayName": "Mac A"
}
```

邀请只允许一次成功使用。二维码中放入短期邀请引用和 Relay 地址，不放入 Codex 令牌、账号 Cookie 或长期设备私钥。

#### 手机提交邀请

```json
{
  "type": "pairing.invite.accept",
  "protocol": 1,
  "inviteId": "invite_...",
  "phoneDeviceId": "phone_...",
  "phonePublicKey": "base64url",
  "nonce": "base64url",
  "requestedScopes": ["session.read", "decision.submit"]
}
```

Mac 端展示设备名称和请求范围。需要用户在 Mac 端明确批准后，Relay 才能建立绑定。扫描二维码本身不等同于批准。

#### 绑定确认

```json
{
  "type": "pairing.bound",
  "protocol": 1,
  "pairingId": "pair_...",
  "pairingVersion": 1,
  "deviceId": "device_...",
  "phoneDeviceId": "phone_...",
  "grantedScopes": ["session.read", "decision.submit"],
  "bindingHash": "base64url",
  "issuedAt": "2026-12-24T11:55:00Z"
}
```

`bindingHash` 由双方设备 ID、公钥、配对版本和范围计算，用于防止中间人替换范围。双方之后的帧使用 TLS，并可使用设备密钥对关键操作签名。

### 3.3 配对安全规则

- 邀请有效期建议为 5 分钟。
- 一个邀请只能成功绑定一次。
- 失败尝试按邀请和来源限速。
- Relay 不接受只凭 `deviceID` 的配对请求。
- Mac 撤销手机后，先持久化递增的撤销版本，再停止续期、清除恢复资格、关闭相关连接和未送达队列，最后向已连接手机发送撤销事件。
- 撤销检查覆盖读取、订阅、回执查询、写入和重连。撤销与写入并发时，以同一权威的持久化顺序裁决，无法确认新鲜度时暂停远程写回。
- 已经交给 Codex 的操作不能被撤销追回，必须单独显示为在途或结果未知。
- 手机丢失时，用户可从其他已登录设备撤销该手机。
- `decision.submit` 是高风险范围，默认不随 `session.read` 一起授予。
- 账号列表范围和会话操作范围分开授权。

## 4. 建立连接和会话

### 4.1 连接握手

```text
Mac → Relay      device.hello
Relay → Mac      device.challenge
Mac → Relay      device.proof
Relay → Mac      device.accepted

Phone → Relay    device.hello
Relay → Phone    device.challenge
Phone → Relay    device.proof
Relay → Phone    device.accepted
```

`device.challenge` 包含随机 nonce、连接代次候选值和过期时间。设备使用本地私钥签名挑战摘要。Relay 验证公钥、配对关系、撤销版本和时间窗口。

### 4.2 连接封套

```json
{
  "protocol": 1,
  "type": "session.snapshot",
  "tenantId": "tenant_...",
  "deviceId": "device_...",
  "codexInstanceId": "codex_...",
  "connectionGeneration": 42,
  "sequence": 183,
  "messageId": "msg_...",
  "sentAt": "2026-12-24T12:00:00Z",
  "expiresAt": "2026-12-24T12:00:30Z",
  "payload": {}
}
```

Relay 只按 `tenantID`、配对关系、`deviceID` 和目标类型做路由，不解释 Codex 内容。Mac 端和手机端需要验证封套中的目标设备和会话，而不能信任手机界面的标题。

## 5. 状态同步模型

### 5.1 Mac 端权威范围

Mac 对以下信息拥有权威：

- Codex 连接状态
- 会话状态
- 当前轮次
- 待处理决策
- Codex 最终回复
- Codex 接受或拒绝结果
- 设备是否可以继续写回

Relay 只拥有连接状态和有限的传输状态。手机的本地缓存不具备权威性。

### 5.2 会话快照

```json
{
  "type": "session.snapshot",
  "snapshotVersion": 7,
  "deviceId": "device_...",
  "codexInstanceId": "codex_...",
  "sessionId": "session_...",
  "state": "waitingForDecision",
  "result": {
    "text": "本轮结果说明",
    "source": "harness",
    "turnId": "turn_..."
  },
  "pendingDecision": {
    "requestId": "decision_...",
    "turnId": "turn_...",
    "revision": 3,
    "kind": "question",
    "expiresAt": "2026-12-24T12:05:00Z"
  },
  "lastSyncedAt": "2026-12-24T12:00:00Z"
}
```

手机只展示 `result` 和 `pendingDecision` 中明确提供的内容。不会从工具输出、文件变化或测试日志自行生成额外结论。

### 5.3 增量事件

```json
{
  "type": "session.event",
  "deviceId": "device_...",
  "codexInstanceId": "codex_...",
  "sessionId": "session_...",
  "baseSnapshotVersion": 7,
  "nextSnapshotVersion": 8,
  "event": "decision.resolved",
  "data": {
    "requestId": "decision_...",
    "resolution": "accepted"
  }
}
```

手机收到 `baseSnapshotVersion` 不等于本地版本时，不能直接应用增量。它应请求最新快照，再继续接收增量。

### 5.4 多台 Mac 的聚合

手机按以下键保存状态：

```text
(deviceId, codexInstanceId, sessionId)
```

同名会话来自不同设备时必须显示设备名称。来自不同 Codex 实例的同一线程标题不能合并。

手机的「全部待处理」是索引视图，不是新的权威状态。点击后回到具体设备和会话，并重新检查版本。

## 6. 离线重连协议

### 6.1 断线记录

Mac 和手机都记录：

- `connectionGeneration`
- `lastReceivedSequence`
- `lastAppliedSnapshotVersion`
- `pairingVersion`
- `revocationVersion`
- `lastConnectedAt`

Relay 可以短期保留有界事件队列，但队列溢出、设备重启或配对版本变化时必须返回 `resyncRequired`，不能继续发送不完整增量。

### 6.2 重连流程

```text
设备重新连接
    ↓
验证公钥、配对版本和撤销版本
    ↓
分配新的 connectionGeneration
    ↓
设备发送 lastAppliedSnapshotVersion
    ↓
Relay 返回增量或 resyncRequired
    ↓
Mac 返回设备和会话快照
    ↓
手机丢弃过期决策
    ↓
手机重新展示有效待处理事项
```

### 6.3 离线操作

手机可以在离线时保存未发送草稿，但不应创建看起来像已提交的决策。回答、批准、拒绝、暂停、继续和普通追问都不得在离线时自动排队。重连后必须先取得快照，由用户重新确认仍有效的操作。提交操作必须带：

```json
{
  "type": "decision.submit",
  "deviceId": "device_...",
  "codexInstanceId": "codex_...",
  "sessionId": "session_...",
  "requestId": "decision_...",
  "turnId": "turn_...",
  "expectedRevision": 3,
  "operationId": "op_...",
  "answer": {"optionId": "beta"}
}
```

Mac 收到后必须重新核对：

- 设备配对仍有效
- `sessionID` 仍属于该 Mac
- `turnID` 仍是当前轮次
- `requestID` 仍在等待
- `expectedRevision` 仍匹配
- 该 `operationID` 没有处理过
- 当前会话连接代次仍有效

任何一项失败都返回 `stale`、`revoked`、`notOwner` 或 `unknown`，不能自动重试为新的操作。

## 7. 操作回执

```text
submitted
  ↓ Relay 接收
relayed
  ↓ Mac 接收
validated
  ↓ LongRun 向 Codex 写回
codexAccepted
  ↓ LongRun 看到后续状态
observed
```

异常状态单独表示：

- `expired` 请求已过期
- `stale` 手机显示的版本过旧
- `rejected` Mac 或 Codex 拒绝
- `unknown` 已保存但无法确认写回结果
- `revoked` 设备授权已撤销
- `offline` Mac 不在线

手机只有在 `observed` 时显示已继续或已处理。`codexAccepted` 仍表示等待状态事件确认。`unknown` 必须提示重新查看会话，不能自动重复提交。

所有操作使用 `operationId` 去重。去重摘要绑定租户、控制设备、配对版本、来源主机、Codex 实例、会话、轮次、待办版本、动作和规范化内容。同一 ID 改内容或改目标返回冲突。Mac 保存覆盖最大迟到窗口和恢复期的处理结果。账本丢失、回退或存储失败时关闭写入，不把查无记录当作从未发送。

## 8. 多设备写入租约

### 8.1 租约范围

租约只针对具体 `sessionID`，不针对整个账号，也不阻止同一账号在多台设备登录。

```json
{
  "leaseId": "lease_...",
  "sessionId": "session_...",
  "ownerDeviceId": "device_A",
  "codexInstanceId": "codex_A",
  "generation": 9,
  "expiresAt": "2026-12-24T12:10:00Z"
}
```

### 8.2 首版规则

首版不支持跨 Mac 自动接管会话。会话在创建守护绑定时固定归属来源 Mac 和 Codex 实例。来源 Mac 离线时，该会话的远程写入暂停，其他 Mac 只能查看自己拥有的会话或在明确授权下查看该会话，不能获得写入权。

### 8.3 租约规则

- 一个会话最多一个 active writer，且首版 active writer 固定为来源 Mac。
- 其他设备可以只读观察。
- 写入租约必须绑定设备、公钥、Codex 实例和连接代次。
- 心跳丢失后进入短暂 orphaned 状态。
- 租约过期前不能由其他设备写入。租约过期只关闭远程路由，不代表旧 Mac 已失去本地写入能力。
- 首版不允许重新认领。未来若开放接管，必须有强一致授权服务、单调 fencing token 和最终写回裁决点。
- 旧 writer 恢复连接时，如果代次已变化，首版只能重新核验来源绑定，不能通过新代次获得另一台 Mac 的写入权。
- 手机操作必须路由到持有租约的 Mac。

Mac 之间不直接互相授权。Relay 维护连接和只读索引，但不把租约过期解释为写入权转移。最终写回只能由来源 Mac 核对本地 Codex 连接后执行。

## 9. 账号列表同步

账号列表同步走独立的 `account.catalog` 资源，不依赖 Codex 登录授权。

```json
{
  "type": "account.catalog.entry",
  "accountRecordId": "account_...",
  "ownerDigest": "digest",
  "displayName": "测试账号",
  "emailDigest": "digest",
  "harness": "codex",
  "planType": "plus",
  "lastUsageSnapshot": {},
  "linkedDevices": ["device_A"],
  "localAuthorization": "required"
}
```

B 设备可以同步并显示这个记录。`localAuthorization: required` 表示 B 只能查看来源设备上的 LongRun 会话，不能在 B 本机直接使用该 Codex 账号。

以下字段永远不能进入账号目录或 Relay 消息：

- ChatGPT Cookie
- OAuth access token
- OAuth refresh token
- Keychain 内容
- 浏览器会话文件
- Codex `auth.json`
- API Key 明文

用户在 B 设备登录时必须走官方 Codex 登录流程。LongRun 只接收登录成功后的身份和额度结果，不接收或转移登录材料。

## 10. 推送和隐私

推送只发送非敏感摘要：

```text
Mac A · Codex · 会话需要你的决定
```

默认不发送：

- 会话正文
- 用户输入全文
- 文件名列表
- 终端输出
- 命令内容
- 账号凭证

手机打开详情后，才通过已认证连接获取 LongRun 状态。Relay 日志只保留计数、错误类别、设备摘要和延迟，不记录会话正文或完整设备指纹。

## 11. 协议错误和版本升级

所有帧带 `protocol` 和 `schemaVersion`。未知消息类型必须安全忽略并回传能力不支持，不得把未知字段转发给 Codex。

协议升级采用能力协商：

```json
{
  "type": "device.capabilities",
  "protocol": 1,
  "features": ["snapshot.v1", "decision-receipt.v1", "pairing-revoke.v1"]
}
```

新手机连接旧 Mac 时，禁用无法安全降级的写入能力，只保留状态查看。新 Mac 连接旧手机时，不发送旧手机无法验证版本的决策操作。

## 12. P0 安全保证

- **配对撤销**：撤销版本先持久化，再停止续期、关闭连接、清除恢复资格和未送达队列。所有读写路径核对撤销版本。已交给 Codex 的操作不能假装被撤销。
- **离线幂等**：离线只保留状态、通知和未发送草稿，不自动提交可执行操作。在线提交使用绑定目标和内容的 `operationId`，重复返回原回执，改意图返回冲突。账本不可靠时禁用写回。
- **写入租约**：首版会话固定归属来源 Mac，不支持跨 Mac 自动接管。租约只用于限制来源主机的远程写入，过期不产生接管权。
- **设备身份**：X25519 用于密钥协商，独立签名密钥用于身份和关键操作。业务帧绑定租户、双方设备、配对版本、连接代次、目标和序列号。

## 13. 产品决策

- 设备配对是 LongRun 授权，不是 Codex 授权。
- Relay 只转发和保存有界传输状态，不执行 Codex 操作。
- Mac 是 Codex 会话和结果的权威端。
- 手机必须按设备、Codex 实例和会话接收状态。
- 重连先快照，再增量，再开放操作。
- 旧版本、旧连接和旧决策必须失效或进入只读状态。
- 同一个账号可以在多台 Mac 使用，但同一会话固定归属一个来源 Mac，首版不支持跨 Mac 自动接管。
- 账号列表可以同步，Codex 登录授权不可同步或云端转移。
- 手机端只展示结果、完成状态和决策字段，不展示工具、测试、文件和终端细节。

本稿只确定协议设计和安全边界，不授权实现、部署或账号迁移。
