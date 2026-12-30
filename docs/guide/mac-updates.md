# Mac 客户端更新

从 0.2.61（构建号 61）开始，安装到可写目录的 LongRun 会在启动后以及每 6 小时检查一次新版本。可以点主窗口左下角的「设置」→「检查更新」，也可以从应用菜单或菜单栏图标的右键菜单检查。演示与自检跳过联网更新。

自动检查在后台进行。只有确认需要更新时，主窗口左下角才显示更新卡片。手动检查时，如果已是最新版本或检查失败，窗口底部会短暂提示结果。

普通更新下载完成后可点「重启更新」，或在没有守护、API 服务和进行中操作时退出应用自动安装。低于最低构建号时，主窗口要求完成更新，允许重试、手动下载或退出。已有守护或 API 服务时，主动重启会先询问。只读镜像中的应用请通过 DMG 拖入「应用程序」。

## Agent 发布

先在构建机配置[客户端服务地址](../../services/relay/README.md#客户端服务地址)。配置随构建生效，客户端自动更新和发布工具使用同一个服务前缀。没有配置时自动更新停用，发布命令会在读取管理凭据前退出。

发布 Mac 上的统一入口是 `python3 Scripts/longrun-agent.py`。命令输出 JSON，失败返回非零状态。所有写入默认预演，核对后追加 `--apply`。如果有 pending，先检查任务，避免覆盖其他人的草稿。示例中的构建号 62 代表下一个待发布版本。

```sh
python3 Scripts/longrun-agent.py status
python3 Scripts/longrun-agent.py release --minimum-build 61 --optional
python3 Scripts/longrun-agent.py policy --minimum-build 61 --force
python3 Scripts/longrun-agent.py policy --minimum-version 0.2.61 --optional
python3 Scripts/longrun-agent.py cancel <待发布任务的revision>
```

发布新版本前，递增 Resources/Info.plist 的 CFBundleVersion 和 CFBundleShortVersionString，更新安装指南，运行 `Scripts/verify.sh --release`。release 从项目读取版本和构建号，上传 dist 中对应的 DMG。任务提交后最多等 150 秒，超时不取消任务。检查 status 的 current、pending、error 和 history。历史记录区分后台与 Agent，最多保留 100 次。旧接口 `Scripts/publish-update.sh 61` 也经过同一队列。

--minimum-version 根据发布历史中的版本号查找构建号，历史未收录时使用 --minimum-build。普通更新保留最低构建号，例如目标 62、下限 61 时，61 可稍后更新。强更把签名清单里的 minimumBuild 设为目标构建号，保留 floor 供后续恢复。取消强更时提交要恢复的下限，下限应低于目标。手工操作可在管理后台的「版本管理」选择上传 DMG 或仅调整策略。客户端依据构建号比较，同一版本的安装包不可覆盖，已发布版本不回退。

发布成功后检查客户端签名清单、官网中英文页面的版本号与下载地址、SHA256SUMS。客户端更新入口和官网各有一份相同的 DMG。只有版本变动才同步网页，策略调整只更换签名清单。若任务失败，检查错误、取消对应 revision，再重新提交。

## 皮肤

```sh
python3 Scripts/longrun-agent.py skins
python3 Scripts/longrun-agent.py skin-draft /path/to/skin.json
python3 Scripts/longrun-agent.py skin-publish Meadow 2
```

将下列 JSON 和素材放在同一目录。用 skins 返回的 slots 确认模板槽位。新建时提供所有槽位，更新时仅提供变化的槽位，其余沿用最新草稿。使用新 ID 前先确认客户端支持对应模板。发布时显式指定已审核的皮肤版本，版本 0 表示下架。选中早期版本会生成更高的版本号重新上架。

```json
{"id":"Meadow","template":"Meadow","name":"暮光书页","edition":"春日版","files":{"cover":"cover.png","Meadow":"Meadow.png","Sunlit":"Sunlit.png"}}
```

## 签名与部署

- 服务端按 LONGRUN_RELEASE_DIR 启用私有队列。版本和皮肤分别配置 LONGRUN_AGENT_RELEASES、LONGRUN_AGENT_SKINS，使用不同的随机值。Mac 凭据使用同名环境变量或权限 0600 的 ~/.config/longrun-release/releases.token 与 skins.token。每个 Agent 仅分配所需作用域。管理后台沿用 LONGRUN_SKIN_ADMIN。
- 将 `releases.py` 放在服务器的 Relay 部署目录。首次启用时，将 `LONGRUN_UPDATES_DIR` 和 `LONGRUN_SITE_DIR` 分别设为更新目录和官网目录的绝对路径，再在部署目录执行 `python3 releases.py init` 导入已签名的线上清单。仅宿主机有权写这两个目录。
- 发布 Mac 在仓库的 `private/ops/release-target.json` 中保存 SSH 主机别名和服务器目录。这个文件由 Git 忽略。将下面的示例替换为实际配置，`updates` 和 `site` 应与初始化时的路径一致。

  ```json
  {
    "host": "release-host",
    "relay": "/srv/longrun/relay",
    "updates": "/srv/longrun/updates",
    "site": "/srv/longrun/website"
  }
  ```

- 发布 Mac 用 launchd 用户任务每 60 秒执行 `Scripts/release-worker.py`，通过 SSH 读取队列并传入上述路径。机器需要登录、联网并能访问本地仓库、dist 和密钥。离线时服务器保留任务。可手动执行一次该脚本处理队列。错误日志在 `~/Library/Logs/LongRun-release-worker.log`。
- 发布私钥位于 ~/.config/longrun-release/updates-ed25519，需单独备份并保持权限 0600。新包要求与本机项目版本、构建号和 dist 中的 DMG 匹配，签名机用 Scripts/CheckUpdate.swift 检验安装包。策略变更只允许复用已经签名的线上安装包。签名机需要 Python 3.9+、cryptography 41+、Swift 6 和 SSH。
- 0.2.60 及之前的客户端没有内置更新器，需要先手动安装一次。0.2.61 起可识别签名策略。
