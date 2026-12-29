<p align="center">
  <img src="docs/assets/readme/longrun-en.webp" width="100%" alt="LongRun — Keep long tasks running. Codex sessions on Mac and resource pools on iPhone">
</p>

<p align="center">
  <a href="https://molmind.cn/LongRun/"><strong>Download</strong></a> ·
  <a href="docs/README.md">Docs</a> ·
  <a href="#codex-launch-skins">Skins</a> ·
  <a href="#contribute-to-longrun">Join</a> ·
  <a href="README.md">中文</a>
</p>

**LongRun** is a companion app for agent harnesses. Keep working in Codex while LongRun monitors your long-running tasks, tracks elapsed time, and shows how much quota is left.

- Group accounts into **resource pools** by project and track five-hour and weekly limits. Each pool averages only confirmed readings. An exhausted account still counts as 0%.
- Enable **automatic continuation** to check for a backup account in the same pool when quota runs low. LongRun only attempts to switch accounts and continue in the original conversation after it verifies the session.
- [Pair an iPhone](docs/guide/iphone.md) to check quota, answer questions, and review approvals while you're away. Tasks keep running on your Mac.

### Quick start

[Download LongRun](https://molmind.cn/LongRun/) and drag it into Applications. Requires macOS 14 or later.

1. In **Accounts**, link your local Codex login to view quota. Sign in through the browser to use independent windows or automatic continuation.
2. In **Resource Pools**, press `⌘N` to create a pool and drag in your current and backup accounts.
3. In **Guard**, choose **Add Codex Guard**, then select a window and a pool. You can monitor the main window first and enable continuation later.

> Save drafts before enabling continuation or switching the main account. Both actions reopen the main window. A manual switch sends no message. Changing the main account also changes the default login for Codex CLI sessions that share it.

<details>
<summary>When does LongRun switch accounts? What happens to drafts?</summary>

- With automatic continuation enabled, LongRun checks for backup accounts at 10% remaining on the current account. At 2% or below, it verifies the account, model, active turn, and queue before trying to switch. Pool averages are for display only.
- Launch an independent Codex window from Accounts. Accounts in the same pool share its project and conversation directories. Confirming a switch in an independent window restarts only that window.
- With macOS Accessibility access, LongRun can try to restore a captured draft to an empty composer in the original conversation. Retrieve any remaining drafts from Guard before quitting LongRun.
- Resolve pending approvals or queued input in Codex. If the outcome is unclear, check the original conversation before sending anything again.
- Phone switching is off by default. Enable it separately on the Mac for the current main window guard.

See [how continuation works](docs/development/guard.md) for the full checks (in Chinese).

</details>

[Demo video](website/assets/longrun-flow.mp4) · [Mac guide](docs/guide/macos.md) · [Build the iPhone app](apps/mobile/ios/README.md) (in Chinese)

### Codex launch skins

Give Codex a different opening scene. Preview four of LongRun’s launch animations below.

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/assets/readme/starfall-still.webp">
    <img src="docs/assets/readme/starfall.webp" alt="Starlight traces a horned silhouette as the character opens her eyes">
  </picture>
  <br><sup>Starfall 2.0 · 星芒觉醒 2.0</sup>
</p>

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/assets/readme/bug-stop-still.webp">
    <img src="docs/assets/readme/bug-stop.webp" alt="A reader closes her book and raises a red stop sign">
  </picture>
  <br><sup>Bugs Beware · Bug 止步</sup>
</p>

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/assets/readme/makima-still.webp">
    <img src="docs/assets/readme/makima.webp" alt="Makima reaches forward as red and black newspaper columns scroll behind the Codex headline">
  </picture>
  <br><sup>Makima Extra · 支配号外</sup>
</p>

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/assets/readme/nightfall-still.webp">
    <img src="docs/assets/readme/nightfall.webp" alt="An inky shadow crosses a mirror and daylight fades into a starry night">
  </picture>
  <br><sup>Nightfall · 永夜降临</sup>
</p>

Open **Launch Skins**, download a skin, preview it, adjust the speed, and select **Apply**. Keep LongRun running and the skin will play the next time you open Codex. Installed skins work offline. Click the animation to skip it.

[Anonymous statistics](services/relay/README.md#使用统计) cover app installations, launches, and skin activity. Separate random identifiers count unique browsers for website downloads and unique local profiles for installations. Reports exclude accounts, hardware IDs, and conversations. In-app sharing is on by default. Turn it off under **Launch Skins → Usage Statistics**.

### Contribute to LongRun

**LongRun currently supports Codex only.** You may run into bugs, especially after a Codex update. If you do, please [open an issue](https://github.com/MolMind/LongRun/issues/new) with your macOS, Codex, and LongRun versions, steps to reproduce the problem, and what you expected to happen.

LongRun has a single maintainer. Keeping up with Codex updates leaves little time to support Claude Code and other agent harnesses. Contributors interested in building and maintaining these integrations are welcome. Bug fixes, documentation improvements, and test reports also help.

Feel free to [discuss an idea](https://github.com/MolMind/LongRun/issues) or [open a pull request](https://github.com/MolMind/LongRun/compare). **The maintainer reviews every pull request.**

#### Local development

From the repository root, run the demo, then quit it and run the checks.

```sh
swift run LongRun --demo
Scripts/verify.sh
```

[Source map](docs/project-brief.md) · [Testing and packaging](docs/development/verification.md) · [Relay and skin administration](services/relay/README.md#服务器部署)

Only test with accounts and workspaces you have permission to use. Remove identifiers, tokens, pairing codes, local paths, and raw logs before sharing anything publicly.

LongRun is made by [MolMind](https://github.com/MolMind) and released under [Apache-2.0](LICENSE). Codex, OpenAI, and other product names and marks belong to their respective owners.
