# iOS 0.1.0 本地联调约定

本文件记录 [Swift 客户端](LongRun/Network) 和 [Python 测试端](Tools/fixture_relay.py) 实际使用的格式，方便接入方复现 [P-05 至 P-08](../../../docs/decisions/cross-device-v1-plan.md) 的手机侧行为。正式 Mac、Relay 和手机三端仍需共同冻结协议与测试向量。目前模拟器回环测试可提交操作，真实远端只开放配对、读取和撤销。

## 传输与编码

- 每对设备一个 WSS 连接。使用系统证书校验、临时 URLSession、禁用重定向。地址不允许用户信息、查询参数或片段。手机发送 UTF-8 JSON 的二进制消息，接收二进制或文本，单帧最多 512 KiB。
- `protocol` 与 `schemaVersion` 均为 1。发送方按 [Frame](LongRun/Network/Wire.swift) 编码，字段名排序，省略没有值的可选字段，无多余空白，斜杠和中文保持原文，整数使用十进制。时间使用带 Z 的 UTC 整秒，如 `2026-12-24T10:00:00Z`。未知字段、重复键或重新编码后字节不一致的消息均拒绝。
- 签名输入为去掉 `signature` 后的整帧。签名使用 Ed25519，摘要使用 SHA-256，二进制统一编码为无填充 Base64URL。`scopeDigest` 对按原始值排序并以单个换行符连接的权限名计算摘要。`bindingHash` 对编码后的 `grant` 计算摘要。`publicKeyFingerprint` 对公钥原始字节计算摘要，界面的短指纹仅展示该摘要前 8 字节的十六进制。
- 默认帧有效期 30 秒，最多 60 秒。拒绝已过期、签发时间超前超过 30 秒或截止时间距现在超过 60 秒的帧。
- 当前依赖 WSS 传输保密，来源设备对会话事实签名。配对还绑定独立的密钥交换公钥。本地测试协议没有启用端到端正文加密，Relay 可见明文。测试只使用虚构数据。

## 配对与权限

扫码内容为 `longrun://pair?relay=<经过百分号编码的WSS地址>&invite=<邀请ID>&digest=<邀请摘要>`。摘要覆盖完整的 [Invitation](LongRun/Network/Pairing.swift)。手输路径由中继地址和 6 到 128 字节的邀请 ID 组成，在手机上核对 Mac 的短指纹。

1. 手机以随机临时 ID 向 Relay 发送 `pairing.invite.lookup`，此时不传稳定设备 ID 和设备公钥。
2. 校验来源签名的 `pairing.invite.created`、中继地址、邀请 ID、有效期和可用权限。扫码路径额外核对摘要。默认只请求 `session.read`。
3. 用户确认后，手机签名发送 `pairing.invite.accept`。手机公钥、配对 nonce 和授权范围均受签名保护。等待期间不将 Mac 加入设备列表。
4. 只有签名的 `pairing.bound` 通过双方设备、公钥、邀请、nonce、版本、租户、授权子集与绑定摘要校验后，才写入本地配对记录。同一工作区只接受同一租户。
5. 在线撤销发 `pairing.revoke`，接收来源签名且版本更高的 `pairing.revoked` 后清理记录。离线的「从此 iPhone 移除」仅清除本机记录，仍须在 Mac 侧撤销。已撤销的配对 ID 不能再次加入。

| 权限 | 用途 |
| --- | --- |
| `session.read` | 设备、Codex、会话与待处理状态 |
| `decision.submit` | 回答问题及单次审批 |
| `session.control` | 追问、暂停与继续 |
| `account.catalog` | 账号展示名、套餐、Mac 登录状态与额度 |
| `pool.read` | 资源池与成员，依赖账号目录 |
| `pool.manage` | 资源池编辑，依赖资源池读取 |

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

`turnCompleted` 仅表示本轮结束。普通状态变化、失败、缺失事件或单独的 `codexAccepted` 都不足以证明操作已处理。来源 Mac 仍须按[主机账本约定](../../../docs/decisions/remote-management-protocol.md)核对真实 Codex 证据。手机不会从关闭通知推断哪一端的答案获采纳。

失联、超时或缺口导致在途操作转为 `unknown`，相同请求版本不再提交。`expired`、`stale`、`rejected`、`revoked`、`offline`、`conflict` 也不自动重试。持久化仅保留关联元数据和未发送文字草稿。资源池使用独立的 `pool.update`，必须从更高版本快照核对 `appliedOperationId`、目标池和完整成员列表。

## 复现

运行 [Tools/verify-relay.sh](Tools/verify-relay.sh)。[RelayTests](LongRunTests/RelayTests.swift) 负责多 Mac、事件缺口、断线、重新加载和幂等。[RelayFlowTests](LongRunUITests/RelayFlowTests.swift) 从普通配对界面输入短码，核对授权、提交、撤销并重启。测试端临时生成密钥并模拟 Mac 的批准与回执，不具有真实 Codex 写回能力。
