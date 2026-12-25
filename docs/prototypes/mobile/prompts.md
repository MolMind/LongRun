# LongRun 手机端原型设计提示词

基于 `docs/decisions/mobile-product-scope.md`、`cross-device-architecture.md`、`cross-device-protocol.md`、`cross-device-v1-implementation.md` 和 `remote-management-protocol.md` 整理。

这些提示词用于生成手机端产品原型图。原型使用虚构数据，只表达产品结构和交互，不代表手机端已经实现。

## 一、统一设计前缀

将下面这段放在每一张图提示词的开头。

```text
Use case: high-fidelity mobile app UI prototype. Design the LongRun iPhone app in Simplified Chinese, portrait 9:19.5, edge-to-edge native mobile screenshot, no phone bezel, no device mockup, no browser chrome, no watermark, no explanatory annotations outside the interface. Use fictional sample data only.

LongRun is a remote decision and completion-status center for Agent sessions. The Mac continues to provide the full Codex working experience. The phone shows only the information required for a user decision: device, Codex instance, guarded session, current state, whether user action is required, Agent result summary, round completion, error state, target state and last sync time.

The phone is not a remote IDE, remote terminal, file browser or full Codex workspace mirror. Never show tool calls, terminal output, test logs, file trees, patch lists, raw streaming generation, code editor UI, or a progress percentage invented by LongRun. Do not imply that LongRun judged task quality or inferred remaining work. Display facts reported by the Harness and label the source device and Codex instance.

Visual language: calm premium utility, near-white and soft graphite surfaces, very light grey grouping areas, deep charcoal text, restrained purple action color, green/amber/red status accents used sparingly, fine Tabler-style outline icons, 16–20pt rounded cards, 12–16pt spacing, clear hierarchy, generous safe-area padding, accessible contrast, large touch targets, compact but legible Chinese typography. Use SF Pro / PingFang SC style type, monospaced rounded numerals for times and IDs. Avoid dashboards, neon gradients, gamified progress rings, heavy shadows, oversized hero headings and dense technical tables.

Navigation model: a bottom tab bar with “待处理”, “设备”, “会话”, and “设置”. “待处理” is an aggregate index only. Every detail screen must visibly retain source device, Codex instance and session context. Use realistic states such as “运行中”, “等待回答”, “等待审批”, “已结束”, “发生错误”, “等待额度”, “设备离线”, “发送结果待确认”.
```

## 二、原型总览图

```text
Create a coherent LongRun mobile prototype flow with six connected screens and a small state map. Keep the same visual system, navigation, sample data and component geometry across all screens.

Screen 1 is the “待处理” inbox. Show two pending items from different Macs. Each card contains source device, Codex name, session title, exact current state, a short Agent-provided question or approval summary, and a clear action. Include a small count badge and a secondary section for “最近完成”. Do not show terminal or tool details.

Screen 2 is the “设备” list. Show “MacBook Pro · 家用” online and “Mac mini · 工作室” offline with last sync time. Each device card shows the number of Codex instances and guarded sessions. Include a clear “添加设备” action and a compact security note only on the pairing screen, not under ordinary controls.

Screen 3 is a Codex instance list for one selected Mac. Show two distinct Codex instances with account display name, masked email, Harness type, online state and session count. The hierarchy must be visibly device → Codex → session. Never attach a session directly to the phone or cloud account.

Screen 4 is the session list and session detail entry. Show sessions grouped by state, with one card requiring a decision, one running, one waiting for quota and one completed. Cards show title, state, target state, last sync time and concise result text. Do not use a percentage to represent progress or task quality.

Screen 5 is a decision detail screen. Show an Agent question with two or three fixed options, an approval request with explicit “批准 / 拒绝 / 取消” actions, and a short confirmation step before submission. Clearly show the originating device, Codex instance, session, round and request version in a subdued metadata row. The user must be able to answer a question, choose one option or approve/reject an authorized operation.

Screen 6 is a receipt and completion state. Show the real lifecycle as separate states: “已提交”, “中继已接收”, “Mac 已接收”, “已核对”, “Codex 已接受”, “已观察到后续状态”. If the result is uncertain, show “发送结果待确认” with “重新读取状态” and “回到会话” actions. Never show “已继续执行” unless the observed state is confirmed.

Present the six screens as a polished product prototype, with consistent transitions and no extra features outside the stated mobile scope.
```

## 三、单屏提示词

### 1. 待处理首页

```text
Create the LongRun mobile “待处理” home screen.

Top bar: LongRun wordmark, a compact connection indicator “2 台设备在线”, and a small settings icon. Below it, title “待处理” with badge “2”.

Primary card: source label “MacBook Pro · 家用 / Codex 个人项目”, session title “IdeaLoom 编辑器重构”, state pill “等待回答”, Agent-provided question “是否保留当前的 Canvas 结构？”, two visible option chips “保留当前结构” and “采用新结构”, and a purple button “查看并回答”.

Second card: source label “Mac mini · 工作室 / Codex 工作 A”, session title “VerseNotch 播放器性能测试”, state pill “等待审批”, text “Agent 请求执行一项已授权操作”, buttons “查看请求” and a small clock line “刚刚同步”.

A muted section “最近完成” contains one compact row “MolMind 分子视图优化 · 本轮已结束”, with source device and “12:42 同步”. Bottom tab bar highlights “待处理”.

Do not show command text, file paths, terminal output, raw logs, progress bars or invented completion percentages. The card must make the required decision obvious without exposing implementation details.
```

### 2. 设备列表与设备离线

```text
Create the LongRun mobile “设备” screen with two device cards.

Title “设备”, top-right button “添加设备”. First card “MacBook Pro · 家用” has a green online dot, “在线”, “最后同步 1 分钟前”, “1 个 Codex · 2 个会话”, and a chevron. Second card “Mac mini · 工作室” has a grey offline dot, “设备离线”, “最后同步 26 分钟前”, “1 个 Codex · 2 个会话”. Its sessions remain readable, but any write action is disabled and replaced by “设备重新连接后可操作”.

Include a small row “已配对 2 台设备” and a separate destructive action “撤销此设备” inside a device action sheet example. Pairing must be represented as Mac-generated one-time invitation, QR/short code, explicit Mac approval and a permission scope. Do not show Codex credentials, cookies, access tokens or transfer-login UI.

Keep the ordinary device list clean. Put security explanation only in the pairing flow and the revocation confirmation sheet.
```

### 3. Codex 与会话层级

```text
Create a LongRun navigation sequence showing the selected device “MacBook Pro · 家用”, then its Codex instances, then guarded sessions.

Screen A header “MacBook Pro · 家用” with online state and last sync time. List two Codex instance cards: “Codex 个人项目” with masked account “yu***@example.com”, Harness “Codex”, “2 个会话”; and “Codex 工作 A” with masked account “a***@example.com”, “1 个会话”.

Screen B header “Codex 个人项目”, with a back path retaining the device name. List sessions “IdeaLoom 编辑器重构 · 等待回答”, “MolMind 分子视图优化 · 本轮已结束”, and “LongRun 客户端回归 · 运行中”. Each row has session state, target state and last sync time.

Make the hierarchy unmistakable: device → Codex instance → session → decision. Use IDs only in a quiet metadata area of the detail screen. Do not use session title, account email or phone name as a routing substitute.
```

### 4. 会话详情与完成状态

```text
Create the LongRun session detail screen for “IdeaLoom 编辑器重构”.

Header shows a back button, session title, a state pill “等待回答”, and an overflow menu. Under it, show the source line “MacBook Pro · 家用 / Codex 个人项目” and “最后同步 14:32”.

A result card contains the Agent-provided summary “已完成当前轮次分析，等待你的选择”. A separate “目标状态” row says “继续执行”. A “本轮状态” row says “Agent 已返回结果”. A “待处理” card contains the exact question, fixed options and a purple action “回答问题”.

Below, show a compact “状态记录” with factual events only: “14:31 Agent 返回结果”, “14:32 等待用户决定”. Include an action “发送下一步要求” as a new follow-up entry point, visually distinct from answering the current request. The follow-up composer must say that it will start a new request and must not look like an answer to the current question.

Do not show token counts, tool steps, terminal lines, files, tests, code, quality ratings or progress percentages.
```

### 5. 问题、方案选择与审批

```text
Create three related LongRun mobile decision states using the same session context.

State 1 “回答问题”: title “保留当前的 Canvas 结构？”, short Agent context, two single-select options, one disabled-until-selected button “提交回答”. Show source “MacBook Pro · 家用 / Codex 个人项目” and round/request version in subdued text.

State 2 “选择方案”: title “选择下一步方案”, three mutually exclusive option cards with one-line descriptions supplied by the Agent. The primary action is “提交选择”. Do not add LongRun recommendations or a ranking.

State 3 “操作审批”: title “Agent 请求执行一项已授权操作”, a concise human-readable description, source session, and three actions “批准”, “拒绝”, “取消”. Show a confirmation sheet for “批准” that repeats the action and target session, then a disabled/loading state while the receipt is pending.

The UI must clearly distinguish answering the original blocking request from sending a new follow-up requirement. Never convert an ordinary follow-up into an approval answer. Never present a network authorization, policy change, full-session permission or unknown operation as an approvable action.
```

### 6. 回执、未知结果、错误与额度等待

```text
Create a four-state LongRun mobile status set for one session.

State A “已提交”: show operation ID shortened for display, timestamp, and a calm progress-to-receipt indicator. Copy says “手机已提交，正在等待 Mac 核对”.

State B “已观察到后续状态”: show green confirmation, “Codex 已接受”, “本轮状态：运行中”, and “最后同步刚刚”. The primary action is “查看会话”.

State C “发送结果待确认”: show amber warning, “连接在写回后中断，当前结果未知”. Actions are “重新读取状态” and “回到会话”. Explicitly do not show success, do not offer automatic resend, and do not duplicate the operation.

State D “等待额度”: show a neutral waiting icon, factual text “会话因额度暂停”, known reset or next-check time only when provided by the source, and “查看会话”. Do not estimate remaining duration or promise automatic continuation.

Also include a small error banner for “会话版本已变化，请刷新后重新确认” and a revoked-device state “此设备访问已撤销”. Keep all messages concise and action-oriented.
```

## 四、负面约束与评审清单

```text
Do not add any of the following to the mobile prototype:
- remote IDE, code editor, workspace tree, file browser or patch viewer
- terminal, shell, command output, test output or tool-call timeline
- full streaming Agent transcript or raw Codex request IDs as the main content
- task-quality score, fake progress percentage, estimated remaining work or inferred completion
- account-login credential transfer, cookie/token/keychain/auth.json screens
- offline auto-submit, queued approval, automatic resend or automatic takeover by another Mac
- direct phone-to-Codex connection or Relay-as-executor wording
- session routing based only on title, email, device display name or account name
- a generic success state before “observed” confirmation

Review every screen for these facts: source device and Codex remain visible, offline state is honest, user actions are tied to a specific session/request revision, destructive or privileged actions require confirmation, stale data asks for refresh, and the interface remains useful without exposing desktop implementation details.
```
