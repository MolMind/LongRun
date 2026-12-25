# 运行中切换登录的隔离验证

测试对象为本机 ChatGPT.app 内置的 codex-cli 0.180.0-alpha.5.1。测试使用临时 HOME、CODEX_HOME、文件凭证存储、独立 stdio app-server、虚构身份和回环 HTTP 服务。子进程的网络沙盒只允许本机回环连接。未连接日常客户端、读取日常凭证或使用真实订阅。

## 方法

1. 在同一个临时 app-server 启动两个独立 thread，各发送一个测试 turn。模拟服务收到两个 Responses 请求后暂不返回。
2. 调用 accountSession/switch，禁止启动浏览器登录。在模拟服务收到工作区交换请求、尚未响应时，检查已收到的 turn/completed 通知。
3. 释放请求，按 turn ID 检查终态和 thread/loaded/list。尝试用原 thread ID 发起下一轮，若未加载则单独验证 thread/resume。模拟服务比对请求的身份和工作区标识，不记录凭证。

## 结果

| 条件 | 两个原轮次 | 原会话仍加载 | 下一请求 |
| --- | --- | --- | --- |
| 重新选择原登录、原工作区 | 均 completed | 均是 | A |
| 指定不同登录 B，隔离进程仅有 A | 切换被拒绝，均 completed | 均是 | A |
| 同一登录，工作区 A 切至 B，模拟路由校验失败后回滚 | 均 interrupted | 均否 | 直接请求返回 thread not found，显式恢复后为 A |

工作区切换重复三次。每次在模拟服务回复第一次工作区交换请求前，两个 turn 均已收到 interrupted。中断发生在工作区路由校验失败之前。

另一次模拟回滚失败后，显式恢复原 thread 再发出的请求携带 B 的工作区标识。该场景的切换 API 返回错误，不能当作成功切号或实际扣费的证据。

## 适用范围

当前隔离实例的 accountSession/list 返回 supportsChatgptAccountSwitching=false。即便在临时配置启用开发中的 chatgpt_account_switching 也未获得双登录能力。未验证两个有效独立登录之间的成功切换或服务端额度归属。此实验足以否决在有活跃任务的共享后台尝试工作区切换的方案。不要将工作区切换与跨登录切换等同。
