# LongRun 多端单仓库方案（讨论稿）

记录多端扩展时的目标布局。当前 Swift Package、源码路径和发布流程保持原状。此稿不决定迁移时间、开源许可、公开范围或服务部署方式。

```text
LongRun/
├── apps/
│   ├── macos/                现有 SwiftUI 客户端及本机守护
│   ├── windows/              Windows 客户端，框架待定
│   └── mobile/               iOS 和 Android，候选 React Native + Expo
├── services/
│   ├── relay/                跨网络中继
│   ├── notification/         推送
│   └── device/               配对、授权和撤销
├── packages/
│   ├── protocol/             消息、版本协商、错误和回执约定
│   ├── schemas/              跨端数据结构和兼容性样例
│   └── design-tokens/        共享设计变量
├── docs/
│   ├── product/
│   ├── design/
│   └── architecture/
├── resources/
├── .github/workflows/
├── LICENSE
└── README.md
```

参考 [Orca](https://github.com/stablyai/orca) 的单仓库管理方式。各端独立管理依赖、构建、签名和发布。共享协议允许新旧版本共存，跨端变更可在同一提交里核对。服务目录划分表达职责，可以合并部署。签名材料、凭据、配对密钥和用户会话内容不入库。

现有核心逻辑先随 Mac 工程保留，等第二个平台有实际复用需求再决定共享边界。现有本机 API 与远程守护授权分开。首次迁移需单独核对 Package.swift、资源引用、构建脚本和验证路径。
