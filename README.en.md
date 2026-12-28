<div align="center">
  <img src="website/assets/longrun-mark.svg" width="78" alt="LongRun">
  <h1>LongRun</h1>
  <p><strong>Let long-running work keep going.</strong></p>
  <p>
    <a href="https://molmind.cn/LongRun/">Website</a> ·
    <a href="README.md">简体中文</a> ·
    <a href="https://github.com/MolMind/LongRun">GitHub</a>
  </p>
</div>

LongRun is an open-source native macOS menu bar companion for Codex. It observes authorized task state, records explicit quota interruptions, waits for resources to return, and goes back to the original conversation when the verified conditions are safe.

LongRun does not replace Codex’s interface or permission model. Approvals, business questions, task content, and completion judgments stay with Codex and the user. LongRun shows task information supplied by the Harness and keeps its own guard records, quota readings, and verification receipts.

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="website/assets/overview.png">
  <img src="website/assets/longrun-flow.gif" width="100%" alt="LongRun animated showcase of guard overview, account quota, menu bar overlay, phone pairing, and mobile quota">
</picture>

<p align="center"><a href="website/assets/longrun-flow.mp4">Watch the HD showcase (MP4)</a></p>

## Quick start

Visit the [LongRun website](https://molmind.cn/LongRun/) for the download entry, platform support, and usage details.

## [Codex launch skins](https://molmind.cn/LongRun/#skins)

Open Launch Skins in LongRun, download a skin, preview it, and adjust the playback speed. Select Apply and keep LongRun running. The animation plays the next time you launch Codex, even offline. Click to skip it.

## What LongRun is for

- Record explicit quota interruptions, wait for resources to return, then re-check identity, model, conversation, and user input.
- Manage local accounts and pools with quota windows, reset times, recent readings, and guard status.
- Keep using the native Codex interface without creating a second chat surface or approving work for you.
- Offer a local mock service that listens only on `127.0.0.1` for an explicitly assigned pool.

## Open-source scope

The repository contains the LongRun macOS client, mobile prototype, static website, build scripts, and public design material. The project is licensed under [Apache-2.0](LICENSE).

Changes involving account authorization, real quotas, or a user’s daily environment should confirm the authorization scope first. Remove account identifiers, tokens, machine paths, and raw runtime logs before opening a public change.

## Contributing to LongRun

Issues and pull requests are welcome for product boundaries, code improvements, and reproducible public problems. Everyday usage and download entry points live on the website.

---

LongRun is made by [MolMind](https://github.com/MolMind). Codex, OpenAI, and other product names and logos belong to their respective owners.
