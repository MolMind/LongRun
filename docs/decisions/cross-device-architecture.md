# 跨设备守护架构与 Codex 账号边界

2026-12-24 · 产品与架构研究稿 · P0 风险已合并 · 不进行开发

参考 [手机端产品范围与跨设备决策稿](mobile-product-scope.md)、[多端单仓库方案](repository-layout.md)、[Orca 手机交互研究](../verification/orca-mobile.md) 和 [P1–P4 双连接实验](../verification/codex-decisions.md)。

## 1. 研究结论

LongRun 可以支持同一手机查看多台 Mac 上的多个守护会话。设备配对、云端中继、离线重连和状态同步都有清晰的工程路径。

Codex 账号可以由同一个用户在多台设备使用。OpenAI 官方账号政策允许用户在多个设备使用自己的账号，但账号仍属于创建它的个人，不能与其他人共享。[OpenAI 账号共享政策](https://help.openai.com/en/articles/10471989-openai-account-sharing-policy)

这个结论不意味着 LongRun 可以把 Codex 登录授权从电脑 A 云端转移到电脑 B。当前没有把 ChatGPT 登录凭证、刷新令牌、浏览器会话或 keyring 内容导出并导入另一台 Mac 的授权依据。LongRun 当前实现也明确不读取或转移这些材料，只通过本机 App Server 观察官方账号和额度。[AccountAccess.swift](../../Sources/LongRunCodex/AccountAccess.swift) 只接受用户提供的 API Key，关联的 Codex 账号通过本机只读连接读取身份和额度。

因此本项目采用以下分界：

- 账号列表和非敏感元数据可以同步。
- Codex 登录授权不跨设备转移。
- B 设备需要用户在 B 上完成官方登录，或使用官方支持的设备授权流程。
- LongRun 不保存、上传或中继 ChatGPT 登录凭证。
- 同一个账号可以在多台设备登录时，仍然需要对具体会话保持单写入者和决策争用控制。

## 2. 跨设备拓扑

```mermaid
flowchart TD
    P[LongRun 手机端]
    R[LongRun Relay]
    A[Mac A · LongRun]
    B[Mac B · LongRun]
    CA[Mac A · Codex]
    CB[Mac B · Codex]

    P <-->|加密长连接| R
    R <-->|设备长连接| A
    R <-->|设备长连接| B
    A <--> CA
    B <--> CB
```

Mac 是执行和授权边界。手机是控制端。Relay 是连接和消息转发层。Codex App Server 只在对应 Mac 上由 LongRun 接入。

Relay 不执行任务，不持有 Codex 登录凭证，不默认保存完整会话正文。它只处理已配对设备的连接、消息路由、短期未送达队列和推送触发。

## 3. 设备配对

推荐使用 Mac 端发起的一次性配对流程。

```text
Mac A 生成一次性配对请求
    ↓
手机扫码或输入短码
    ↓
Relay 验证短期配对票据
    ↓
双方交换设备公钥和设备描述
    ↓
Mac 明确批准手机访问范围
    ↓
Relay 保存设备公钥和撤销状态
```

配对票据需要：

- 短时有效
- 单次使用
- 绑定发起设备
- 手机提交公钥后再绑定目标手机
- 不能替代 Codex 登录凭证
- 不能授予其他设备的访问权

设备关系应使用稳定的 `deviceID` 和公钥标识。设备显示名、系统版本、在线时间和 LongRun 版本可以同步。设备密钥只保留在设备本地，Relay 只保存公钥、配对关系和撤销状态。

手机配对成功后，Mac 仍应让用户选择具体 Codex 实例和具体会话范围。配对设备默认不能读取所有会话。

## 4. 云端中继

Relay 建议采用双向出站连接。

- Mac 主动连接 Relay
- 手机主动连接 Relay
- Relay 根据配对关系转发帧
- 手机和 Mac 不要求互相暴露公网端口
- Mac 断线时，Relay 标记设备离线
- 手机只收到该设备授权范围内的状态

Relay 的最小职责包括：

- 设备连接和心跳
- 配对关系查询
- 设备撤销传播
- 按设备和会话路由消息
- 有界的状态事件、回执元数据和通知队列，不保存离线可执行操作正文
- 推送通知触发
- 连接代次管理

Relay 不应具备以下职责：

- 代表 Mac 执行 Codex 操作
- 代替 Mac 判断会话是否完成
- 修改 Codex 消息
- 存储 ChatGPT 登录材料
- 在没有 Mac 在线确认时宣称操作成功

## 5. 消息和状态同步

所有手机操作都要有明确的目标层级。

```text
deviceID
└── codexInstanceID
    └── sessionID
        └── turnID
            └── requestID / revision
```

状态消息使用单调递增的设备连接代次和会话版本。示意结构如下：

```text
DeviceEnvelope
├── deviceID
├── connectionGeneration
├── sequence
├── sentAt
├── expiresAt
├── payloadType
└── payload
```

```text
SessionSnapshot
├── deviceID
├── codexInstanceID
├── sessionID
├── sessionRevision
├── state
├── result
├── pendingDecision
└── lastSyncedAt
```

手机端收到旧的 `connectionGeneration`、旧的 `sequence` 或不匹配的 `sessionRevision` 时，只能刷新状态，不能提交操作。

操作回执至少需要区分：

1. 手机已提交
2. Relay 已接收
3. Mac 已接收
4. Mac 已核对会话归属
5. Codex 已接受
6. LongRun 已观察到后续状态
7. 结果未知，需要重新读取

只有第 6 种状态可以显示为已继续或已完成。第 7 种状态必须提示用户回到会话核实。

## 6. 离线和重连

### 手机离线

Mac 继续本地守护。Relay 可以保存有限的状态快照和未送达通知，但不应无限积累完整会话正文。

手机重新连接后：

1. 读取设备当前连接代次
2. 请求设备快照
3. 比较会话和待处理请求版本
4. 丢弃过期操作
5. 重新展示仍有效的决策
6. 再允许新的手机操作

### Mac 离线

手机显示最后同步时间和离线状态。手机可以保存用户尚未提交的草稿，但不能把草稿显示为已发送。除非 Mac 重新上线并确认接收，Relay 不应把任何操作标记为已执行。

### Mac 重启或切号

Mac 重启后生成新的连接代次。旧连接和旧操作不能凭原 ID 恢复写入。切换 Codex 账号、撤销设备或改变本机守护授权时，旧会话卡片应失效，必须重新核对设备、Codex 实例、账号和会话归属。

## 7. 多台 Mac 同时操作

多台 Mac 可以同时在线，也可以同时守护不同会话。

```text
Mac A · Codex A · 会话 1  ← 独立写入权
Mac A · Codex A · 会话 2  ← 独立写入权
Mac B · Codex B · 会话 3  ← 独立写入权
```

不同会话之间不需要互斥。相同会话的写入权必须由实际持有 Codex 连接的 Mac 决定。手机操作需要指定 `deviceID` 和 `sessionID`，不能只按会话标题或账号邮箱路由。

如果同一 Codex 账号在两台 Mac 登录，账号级别不应直接阻止两台设备在线。首版不支持跨 Mac 自动接管会话。每个会话固定归属创建守护绑定的来源 Mac，来源 Mac 离线时其他 Mac 只能查看，不能写入。额度和账号策略由 Codex 服务端决定。LongRun 仍需对每个会话保持单次决策的唯一提交，避免两个设备对同一请求同时写回。

同一个会话出现两个 LongRun 主机时，首版拒绝形成第二个写入主机。租约只标记来源 Mac 的远程写入资格：

- 一个会话只有一个 active writer，且固定为来源 Mac
- 其他 Mac 只能观察
- 租约包含设备、公钥、连接代次和过期时间
- 主机离线或租约过期只暂停远程写入，不产生自动接管权
- 只有未来通过单独产品决策和强一致裁决验证后，才可讨论显式接管

这套互斥属于 LongRun 的会话写入保护，不是 Codex 账号登录互斥。

## 8. A 设备添加账号，B 设备同步账号列表

需要区分账号列表和账号授权。

### 可以同步的部分

A 设备添加账号后，可以将下列非敏感信息同步给用户自己的 B 设备：

- LongRun 账号记录 ID
- 显示名称
- 脱敏邮箱或邮箱摘要
- Harness 类型
- 账号来源类型
- 计划类型
- 最近一次额度快照
- 最近同步时间
- 是否需要在本机重新登录
- 账号当前绑定的设备集合

B 设备可以显示这条账号记录，提示「此账号尚未在本机授权」，并提供在 B 设备上登录的入口。

### 不可以直接同步的部分

不应通过 LongRun 云端同步：

- ChatGPT 登录 cookie
- OAuth access token
- OAuth refresh token
- keychain 内容
- 浏览器会话目录
- Codex `auth.json`
- 任何能让 B 设备免登录使用 A 设备授权的导出文件

LongRun 当前代码已经避免读取日常 Codex 登录文件。这个边界应继续保持。

### 推荐的用户体验

```text
B 设备
└── 账号列表
    └── 账号 A · 来自 Mac A
        状态：已同步账号记录，尚未在本机登录
        操作：在本机登录 / 仅查看 Mac A 上的守护会话
```

如果用户只想从 B 查看 Mac A 上的会话，B 不需要获得 Codex 授权。Mac A 继续作为 Codex 接入主机，B 只通过 Relay 访问 Mac A 已授权的 LongRun 状态。

如果用户希望 B 直接运行 Codex 或守护 B 本机的会话，必须在 B 上单独完成官方登录。账号列表同步只能减少重新选择账号的成本，不能替代登录授权。

## 9. Codex 多设备登录与账号互斥

OpenAI 官方说明允许用户在多个设备使用自己的账号。[OpenAI 账号共享政策](https://help.openai.com/en/articles/10471989-openai-account-sharing-policy)

官方的 Active sessions 页面可以显示部分 ChatGPT、Codex 或 API Platform 的第一方会话，并支持查看和退出会话，但官方说明明确列出 Codex CLI sessions 不在该页面管理范围内。[Active sessions](https://help.openai.com/en/articles/20001257-managing-active-sessions-in-chatgpt)

因此当前可以得出的结论是：

- 不能把「允许多个设备使用账号」解释为 LongRun 可以导出或转移授权。
- 不能依赖 Active sessions 作为 LongRun 的设备租约或会话状态源。
- 同账号多设备登录可以作为产品假设，但仍要尊重账号额度、计划和风控限制。
- LongRun 不需要做账号级互斥来阻止用户在两台 Mac 登录同一账号。
- LongRun 需要做会话级写入互斥和决策请求级唯一提交。

这是基于官方账号政策和当前本地 Codex 实验的架构推断。尚未验证某个具体账号计划在两台 Mac 上同时运行长任务时的实际额度、风控或远程会话限制，因此不把它承诺为无限并发。

## 10. 决策结论

1. 支持一部手机查看多台 Mac 的多个 Codex 守护会话。
2. 设备配对采用设备公钥和一次性短期票据，不传输 Codex 凭证。
3. Relay 只做连接、路由、有限队列和通知，不执行 Codex 任务。
4. 离线重连采用快照、序列号、连接代次和会话版本核对。
5. 多台 Mac 可以同时在线，LongRun 不做账号级互斥。
6. 同一会话仍采用单写入者租约和决策请求唯一提交。
7. A 设备添加的账号记录可以同步到 B 设备。
8. Codex 登录授权不能云端转移。B 设备需要运行 Codex 时必须单独完成官方登录。
9. 账号列表同步只提供识别和入口，不提供免登录授权。

本稿记录研究结论和产品边界，不授权手机端、Relay、账号同步或设备配对的实现。
