# 移动端远程管理验证清单

2026 年 12 月 24 日 · macOS arm64 · Codex 26.1218.51550 · 内置 CLI 0.180.0-alpha.5.1

## 当前结论

LongRun 已经在隔离 App Server 中接入 `CodexChannel` 的请求通知、状态读取、原请求写回、回执、重连和重复操作保护。真实独立登录档案也完成了持久会话验证。手机 UI、设备配对、公网中继和日常 GUI 写入仍未开放。

### 1. 一个池能否守护多个会话

数据结构和守护账本已经改为一池一守护 Codex。一个资源池绑定一个稳定的独立环境标识，环境内可以同时观察多个项目和会话。会话记录只作为环境内部状态，用户通过池级入口开始或停止守护 Codex。

隔离回归验证了两个会话可以同时存在于同一 App Server。LongRun 现在把它们作为同一池级 Codex 守护的子会话，并在池额度确认耗尽时启动同池候选账号，逐个尝试恢复原线程。跨账号恢复被服务端拒绝的会话会进入待核对状态，当前不会盲目重发。

### 2. 会话状态、总结、追问和审批

LongRun 通过 `thread/list`、`thread/read` 和 `thread/turns/list` 读取会话。终态判断同时检查轮次状态和消息项。只有 `completed` 轮次中的普通 `agentMessage` `final_answer` 才算总结。`interrupted`、`failed`、运行中轮次和只有预览的消息都不能当作完成结果。

本轮真实独立登录验证保留了四个受控会话。它们都在专用工作目录创建，未连接已经打开的 GUI 后台。

| 样本 | 真实验证 | 结果 |
| --- | --- | --- |
| A · 结果与追问 | 创建持久会话，读取第一轮总结，由第二个 LongRun 连接发送追问 | 第二轮只新增一条用户消息，模型准确返回 `OK-` 加第一轮随机标签 |
| B · 审批取消 | 创建命令审批请求，提交 `cancel` 两次 | 只写回一次，轮次变为 `interrupted`，命令记录为 `declined`，没有输出 |
| C · 选择与重连 | 等待阻塞式选择，断开后重连，提交旧选择和新选择 | 旧请求被拒绝，新请求获得新版本，选择 `Teal` 只写回一次，原轮次完成 |
| D · 异步选择 | 让模型把选择作为异步消息保存，关闭测试后台，再由新后台读取历史并续接 | 选项保留在原轮次。LongRun 没把它误报成总结，发送 `Teal` 作为下一轮用户消息后，模型返回了约定的前缀和选项 |

A 到 D 会话均保留在独立登录档案中。只读重开进程能按账号范围读到线程、轮次、用户消息 ID、标题、状态和 token 使用记录。额度读数是测试时的服务端快照，不是账单结算值。

阻塞式 `request_user_input`、命令审批和文件审批已经在隔离 App Server 中完成协议回归。真实账号验证了阻塞式选择和命令取消。异步选择属于已经完成的消息，它没有可等待的 JSON-RPC 请求，因此手机应展示为待用户继续处理的会话内容，用户选择后再启动新的 `turn/start`。

### 3. 创建、删除和会话管理

真实独立账号已验证 `thread/start` 创建持久会话、`thread/list` 列出、`thread/read` 读取、`thread/turns/list` 读取历史，以及新后台 `thread/resume` 续接同一会话。隔离未登录 App Server 还验证了命名、归档、恢复和删除一个新建叶子线程，并确认其他线程不受影响。

真实账号没有执行删除。删除是不可逆操作，隔离删除回归已经覆盖 App Server 的行为，但它不能替代真实账号删除验收。当前 LongRun 生产代码还没有向手机暴露创建、删除、归档或重命名入口，`RecentThreads` 主要提供只读会话发现，远程写回路径专注于原请求和后续轮次。手机会话管理仍需要接入层、权限确认和删除前确认。

## 非干扰边界

- 独立测试只复用专用登录档案的认证状态。
- 没有连接或写入用户正常使用的 Codex GUI 后台。
- 没有向用户现有会话发送消息、入队消息或删除会话。
- 额度只做读取和快照记录。真实测试使用了少量新轮次，不能把额度变化解释成准确计费。
- 进程归属、账号、工作目录、模型提供方和线程 ID 每次都会复核。无法确认时保持只读并停止写回。

## 本地回归结果

Debug 和 Release 都通过。每次完整回归包含 41、65 和 6 个测试的三个通过汇总，共 112 个测试记录，0 失败。真实模型测试默认跳过，避免无意消耗额度。

```sh
unset LONGRUN_LIVE_REMOTE LONGRUN_ISOLATED_LOGIN
LONGRUN_TEST_CODEX=1 LONGRUN_STRESS_CODEX=1 swift test \
  --scratch-path .build/remote-verification

unset LONGRUN_LIVE_REMOTE LONGRUN_ISOLATED_LOGIN
LONGRUN_TEST_CODEX=1 LONGRUN_STRESS_CODEX=1 swift test \
  --scratch-path .build/remote-verification -c release
```

只读检查已有独立登录档案的历史，可以使用 [verify-session-history.py](../../Scripts/verify-session-history.py)。它只允许 `initialize`、`account/read`、`thread/list`、`thread/read` 和 `thread/turns/list`，不会启动轮次、恢复线程、审批或删除会话。

```sh
python3 Scripts/verify-session-history.py \
  --login-root <temporary-login-root>
```

真实模型验收需要用户明确授权、专用登录档案和一次性执行。已有 A 到 D 的记录无需重复运行。

## 仍然开放的验证项

- 用户当前 GUI 后台的审批同步、草稿保护、焦点保护和抢占保护。
- 后台进程崩溃后对原生待办的恢复。
- 手机 UI、设备配对和公网中继。
- 同一独立环境内多会话的真实 GUI 观察，以及账号切换策略。
- 真实账号的删除确认和删除后的恢复策略。

相关实现见 [远程管理协议](../decisions/remote-management-protocol.md)、[连接收发](../../Sources/LongRunCodex/Protocol.swift) 和 [会话管理测试](../../Tests/LongRunCodexTests/SessionManagementTests.swift)。
