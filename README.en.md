<div align="center">
  <img src="website/assets/longrun-mark.svg" width="78" alt="LongRun">
  <h1>LongRun</h1>
  <p><strong>Let long-running work keep going.</strong></p>
  <p>
    <a href="https://molmind.cn/LongRun/">Website</a> ·
    <a href="docs/README.md">Docs (中文)</a> ·
    <a href="README.md">简体中文</a> ·
    <a href="https://github.com/MolMind/LongRun">GitHub</a>
  </p>
</div>

LongRun is a native macOS menu bar app for managing Codex accounts, resource pools, and long-running tasks. It monitors authorized accounts and can resume work in the original conversation when the required checks pass. Keep using Codex on your Mac or respond to available actions from a paired iPhone.

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="website/assets/overview.png">
  <img src="website/assets/longrun-flow.gif" width="100%" alt="LongRun animated showcase of guard overview, account quota, menu bar overlay, phone pairing, and mobile quota">
</picture>

<p align="center"><a href="website/assets/longrun-flow.mp4">Watch the HD showcase (MP4)</a></p>

## Quick start

1. [Download LongRun](https://molmind.cn/LongRun/) for macOS 14 or later.
2. In Accounts, link a local login to read its quota or sign in through the browser. Create a pool and drag accounts into it.
3. In Guard, choose Add Codex Guard, then select a window and pool. See the [Mac guide](docs/guide/macos.md) or [iPhone pairing guide](docs/guide/iphone.md) in Chinese.

### Launching Codex and switching accounts

- Launch an independent native Codex window from Accounts. Members of a pool reuse its project and conversation directories. If a native window is already open in that pool, confirming the switch restarts only that window. To change the default login, choose the main window switch in the account menu. Save drafts first. The main window opens or restarts immediately after the account checks. Codex CLI sessions that share the default login are also affected. A manual switch sends no message.
- When the current main window account belongs to the selected pool, quota monitoring can start while the window stays open. Enabling automatic continuation from the guard card restarts the main window directly. Read-only linked accounts need browser authorization first.
- With automatic continuation enabled, LongRun checks for a spare account in the same pool at 10% remaining and checks identity, model, turn, and queue again at 2% or below. Resolve pending approvals or queued input in Codex. If the result is uncertain, check the original conversation before sending anything again.
- With macOS Accessibility access, LongRun can try to restore a recognized draft to an empty composer in the original conversation. Retrieve any captured draft that could not be restored from the guard view before quitting LongRun. Phone switching is off by default and requires separate permission for the current guard on the Mac.

## [Codex launch skins](https://molmind.cn/LongRun/#skins)

Open Launch Skins in LongRun, download a skin, preview it, and adjust the playback speed. Select Apply and keep LongRun running. The animation plays the next time you launch Codex, even offline. Click to skip it.

Anonymous usage sharing is on by default. It shares app launches and skin events with the relevant skin ID and versions. No account data, device IDs, or conversations are included. You can turn sharing off at any time under Launch Skins → Usage Statistics.

## Development and contributions

Run `swift run LongRun --demo` from the repository root to try the demo. Use `Scripts/verify.sh` for routine checks. This repository includes the macOS and iPhone clients, Relay service, and static website. The project is licensed under [Apache-2.0](LICENSE).

[Documentation in Chinese](docs/README.md) · [Source map](docs/project-brief.md) · [Testing and packaging](docs/development/verification.md) · [Server and skin administration](services/relay/README.md#服务器部署)

Issues and pull requests are welcome. Confirm authorization before testing with real accounts or workspaces. Remove account identifiers, tokens, pairing codes, local paths, and raw logs from public changes.

---

LongRun is made by [MolMind](https://github.com/MolMind). Codex, OpenAI, and other product names and logos belong to their respective owners.
