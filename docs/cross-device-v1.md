# LongRun 跨设备 v1

## 连接流程

Mac 点侧边栏二维码，LongRun 向 NAS 注册主机公钥，完成 WSS 挑战认证后显示 5 分钟有效的一次性邀请。iPhone 点「扫描连接」，用相机扫码并核对公钥指纹，选择权限后请求批准。Mac 批准后，手机使用独立设备密钥连接。详细步骤见 [iPhone 安装与连接](../apps/mobile/ios/README.md)。

公网入口为 [LongRun Relay](https://api.gameghostgo.com/LongRun/)，实时地址是 `wss://api.gameghostgo.com/LongRun/v1/ws`。Mac 首次连接使用已有注册配置或通过 SSH 别名 `Nas` 读取注册令牌。令牌只保存在 Mac 钥匙串或部署环境，不写入二维码和 iPhone。部署参见 [NAS 说明](../services/relay/nas/README.md)。

## 数据和权限

- `MacPairingService` 在展示二维码前校验邀请的设备、双公钥、租户、有效期和服务地址。二维码包含邀请标识、摘要和 WSS 地址。
- Mac 本地只为明确批准的手机保存公钥和权限。同步请求必须通过手机签名、路由和权限校验。默认只同步受守护的会话标题和状态。账号、额度和资源池目录各按授权过滤。会话正文、工具输出、密钥与审批内容不进入快照。
- 手机校验 Mac 签名后显示状态。连接前台时 Mac 定期推送快照，离线时手机保留已验证缓存，恢复后重新认证。线上不会向 Codex 提交远程命令或修改资源池。
- 设备在线时可在 iPhone 的设备详情中撤销配对。Relay 撤销绑定并通知两端。确认撤销后，旧身份不能靠重用邀请或旧绑定恢复访问。
- 调试用独立服务请参阅 [Relay 后端](../services/relay/README.md)。正常使用无需另开命令行主机。

## 验证

在仓库根目录运行以下命令。

```sh
python3 -m unittest discover -s services/relay/tests -v
Scripts/verify.sh --release
apps/mobile/ios/Tools/verify.sh
apps/mobile/ios/Tools/verify-relay.sh
Scripts/verify-nas-pairing.sh
```

最后一项连接真实 NAS 服务，使用临时身份和隔离模拟器。相机、实际设备签名、后台恢复与日常工作区同步需另用 iPhone 确认。
