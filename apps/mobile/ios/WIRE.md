# iPhone 与 Mac 联调协议

[连接指南](../../../docs/guide/iphone.md) · [手机传输层](LongRun/Network/DeviceChannel.swift) · [Mac 配对服务](../../../Sources/LongRunCodex/MacPairingService.swift) · [Relay](../../../services/relay/README.md)

## 传输与编码

- 每对设备一个 WSS 连接。使用系统证书校验、临时 URLSession、禁用重定向。地址不允许用户信息、查询参数或片段。手机发送 UTF-8 JSON 的二进制消息，接收二进制或文本，单帧最多 512 KiB。
- `protocol` 与 `schemaVersion` 均为 1。发送方按 [Frame](LongRun/Network/Wire.swift) 编码，字段名排序，省略没有值的可选字段，无多余空白，斜杠和中文保持原文，整数使用十进制。时间使用带 Z 的 UTC 整秒，如 `2026-12-24T10:00:00Z`。未知字段、重复键或重新编码后字节不一致的消息均拒绝。
- 签名输入为去掉 `signature` 后的整帧。签名使用 Ed25519，摘要使用 SHA-256，二进制统一编码为无填充 Base64URL。`scopeDigest` 对按原始值排序并以单个换行符连接的权限名计算摘要。`bindingHash` 对编码后的 `grant` 计算摘要。`publicKeyFingerprint` 对公钥原始字节计算摘要，界面的短指纹仅展示该摘要前 8 字节的十六进制。
- 默认帧有效期 30 秒，最多 60 秒。拒绝已过期、签发时间超前超过 30 秒或截止时间距现在超过 60 秒的帧。
- 当前扫码绑定使用 [PhoneLink](../../../Sources/LongRunCodex/PhoneLink.swift) 封装业务消息。设备对原始帧签名，再用配对密钥加密，外层保留路由字段。握手、撤销及错误消息另行校验。旧只读绑定和本地测试使用的兼容路径不提供同等的正文加密。

## 配对与权限

1. Mac 注册主机并创建一次性邀请。当前二维码含 `relay`、`invite`、`digest` 与一次性 `key`。不要记录完整二维码或 URL。服务端注册令牌留在 Mac 和服务器。
2. 手机以随机临时 ID 发送 `pairing.invite.lookup`，核对 `pairing.invite.created` 的来源签名、[邀请](LongRun/Network/Pairing.swift)摘要、地址、权限与有效期。
3. 当前扫码路径要求 `scanRequired` 和受信任的 WSS 地址。手机对包含设备公钥、nonce、完整授权范围和 `scanProof` 的 `pairing.invite.accept` 签名。Mac 只自动接受仍在显示且证明有效的当前邀请。模拟器短码和旧只读邀请走独立路径。
4. 手机验证 `pairing.bound` 中双方身份、公钥、邀请、nonce、版本、租户、权限和摘要后保存绑定。[设备密钥](LongRun/Network/Identity.swift)存入本机钥匙串，缓存使用 AES-GCM 加密。
5. 在线撤销使用 `pairing.revoke`。确认 `pairing.revoked` 后清理绑定。Mac 离线发起断开时先停用本地授权，恢复联网后完成撤销。仅从 iPhone 移除本地记录无法撤销 Mac 授权。

| 权限 | 用途 |
| --- | --- |
| `session.read` | 设备、Codex、会话与待处理状态 |
| `decision.submit` | 回答问题及单次审批 |
| `session.control` | 追问、暂停与继续 |
| `account.catalog` | 账号展示名、套餐、Mac 登录状态与额度 |
| `pool.read` | 资源池与成员，依赖账号目录 |
| `pool.manage` | 资源池编辑，依赖资源池读取 |
| `account.manage` | 刷新额度、排序、调整归属或申请换号，依赖账号目录 |

[账号与资源池操作](../../../Sources/LongRunCodex/PhoneCatalog.swift)还要核对动作对应的权限。移动成员需要 `pool.manage`。切换主窗口还需要 `pool.read`、`session.control` 和 Mac 上当前守护的单独授权。

## 连接和恢复

`device.hello → device.challenge → device.proof → device.accepted → sync.request → session.snapshot`

手机签名 hello 和 proof。Relay 握手响应通过 WSS 认证，必须匹配绑定、随机挑战及递增的连接代次。会话快照、增量、心跳和业务回执还需用配对时固定的 Mac 公钥验签。实际能力取手机声明与对端返回的交集，`snapshot.v1` 和 `pairing-revoke.v1` 是建立连接的必要条件。

[设备状态机](LongRun/Model/DeviceState.swift) 以 `deviceId + codexInstanceId + sessionId` 读取会话。每次连接从完整快照开始，增量的 `sequence`、`baseSnapshotVersion` 和 `nextSnapshotVersion` 必须连续，目标会话的 `sourceRevision` 必须增加。缺口或 `sync.resyncRequired` 会关闭提交并重新索取快照。目录只接受已授权字段。设备上限为 32 个实例、合计 500 个会话、256 个账号、128 个池。

`host.status` 只能延长当前同版本状态的有效期。超时或进入后台后断开连接并关闭提交。前台重连退避从 1 秒增长至 60 秒，另加最多 500 毫秒抖动。重连后重新认证与同步，不重放操作。

## 回执与证据

`decision.submit` 绑定手机、来源 Mac、配对和撤销版本、Codex 实例、会话、轮次、请求、期望版本、连接代次、快照版本以及唯一操作 ID。固定选项必须来自原题，每题恰好一个回答。普通追问额外生成 `clientUserMessageId`，不复用审批或问题答复。

手机本地进入 `submitted`，随后按顺序消费 `relayed → hostReceived → validated → codexAccepted → observed`。只有来源签名的 `decision.receipt.observedEvidence` 和独立的 `session.event` 同时匹配操作、事件、请求、轮次、事件类型和更新后的会话版本，才显示「已处理」。两者可以乱序到达。

| 动作 | 匹配事件 |
| --- | --- |
| 回答、批准、拒绝、取消 | `requestResolved` |
| 普通追问 | `turnStarted` |
| 暂停 | `paused` |
| 继续 | `resumed` |

`turnCompleted` 仅表示本轮结束。普通状态变化、失败、缺失事件或单独的 `codexAccepted` 都不足以证明操作已处理。来源 Mac 仍须按[主机账本约定](../../../docs/development/guard.md#手机操作与并发)核对真实 Codex 证据。手机不会从关闭通知推断哪一端的答案获采纳。

失联、超时或缺口导致在途操作转为 `unknown`，相同请求版本不再提交。`expired`、`stale`、`rejected`、`revoked`、`offline`、`conflict` 也不自动重试。未发送的文字可保留为草稿，审批不会加入离线队列。

账号和资源池分别使用 `catalog.update` 与 `pool.update`。手机从更新后的快照核对 `appliedOperationId` 和目标状态，例如成员列表、账号顺序或主窗口当前账号。错误由 `catalog.receipt` 返回。

## 复现

运行 [Tools/verify-relay.sh](Tools/verify-relay.sh)。[RelayTests](LongRunTests/RelayTests.swift) 负责多 Mac、事件缺口、断线、重新加载和幂等。[RelayFlowTests](LongRunUITests/RelayFlowTests.swift) 从普通配对界面输入短码，核对授权、提交、撤销并重启。测试端临时生成密钥并模拟 Mac 的批准与回执，不具有真实 Codex 写回能力。
