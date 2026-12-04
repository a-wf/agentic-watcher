# Agentic Watcher

A local-first macOS menu-bar app for observing **GitHub Copilot CLI** sessions, sub-agent activity, and token usage from local logs. Provider-neutral branding describes a future direction, not support for other providers today. This is an independent project, not an official GitHub product.

**v0.1.0-beta.1 targets macOS 13+ on Apple Silicon only.** Intel and universal release builds are not supported for this beta.

## Features

- Observed sessions with nested sub-agent invocations, session names, model information, and bounded in-memory detail text where available.
- A pinnable menu-bar popup, source-coverage indicators, and manual collection refresh.
- Tokens views for daily, monthly, and retained-history usage, model/tool breakdowns, and locally logged quota snapshots.
- Copilot billed amounts where reported, with clearly labelled fallback cost estimates otherwise. Optional manual refresh of fallback model prices from models.dev.
- Local aggregate history, configurable retention/backfill, and a stored-history reset.

## Install a downloaded beta

Release packaging produces `Agentic-Watcher-v0.1.0-beta.1-macos-arm64.zip` and `SHA256SUMS`. No published download is implied by these instructions; use them only when those files are available from a release you trust.

1. Download both files into the same folder and verify the archive before opening:
   ```sh
   shasum -a 256 -c SHA256SUMS
   ```
   A checksum checks integrity against the supplied checksum file, not publisher identity.
2. Quit Agentic Watcher if it is running. Expand the ZIP and move **Agentic Watcher.app** into Applications, replacing the existing app when updating or reinstalling. Preferences and stored data stay in their existing locations.
3. Open the app. This beta is **ad-hoc signed, not Developer ID signed or notarized**. If Gatekeeper blocks it, use **System Settings → Privacy & Security → Open Anyway** only if you trust the release and its source. If that option is unavailable, stop rather than disabling security protections.

Fresh downloaded-app installation and Gatekeeper behavior on other Macs have not been independently verified. See the [beta release notes](docs/releases/v0.1.0-beta.1.md).

### Version & Updates

Open **Settings → Version & Updates** for the installed release and **Check for Updates**. Only explicitly packaged builds carry an exact release label; older ZIPs and local builds show their numeric bundle version/build when available and **Installed release unknown**, never an inferred beta version.

Checking is manual only. It queries the first 30 public [GitHub releases](https://github.com/a-wf/agentic-watcher/releases), includes visibly labelled prereleases, and selects the highest SemVer with matching app `macos-arm64` ZIP metadata (macOS 13+, native Apple Silicon builds only). It is a bounded listing, not a search of all historical releases. The app shows newer/current/running-newer/unknown-installed results or an error with Retry. Download/reinstall links open trusted repository release pages in your browser; this check never downloads, installs, executes or replaces an update.

## Build from source

On an Apple Silicon Mac with macOS 13+ and a Swift 5.9+ toolchain (Xcode or Command Line Tools):

```sh
cd macos/CopilotAgentsMonitoring
./scripts/install-app.sh --no-install
open "build/Agentic Watcher.app"
```

Omit `--no-install` to install to `/Applications` (or `~/Applications` when needed); `--dest DIR` selects another directory. The script does not remove older differently named apps. SwiftPM product/module names and existing data locations retain `CopilotAgentsMonitoring` for compatibility.

From `macos/CopilotAgentsMonitoring`, fetch the pinned runtime before packaging either the beta or a stable release. To prepare the default beta ZIP locally without installing or publishing, run:

```sh
./scripts/fetch-llama-runtime.sh
./scripts/package-release.sh
```

The no-argument default remains `0.1.0-beta.1`. To prepare [stable `0.4.1`](docs/releases/v0.4.1.md), pass `./scripts/package-release.sh 0.4.1`; it creates `macos/CopilotAgentsMonitoring/build/releases/v0.4.1/Agentic-Watcher-v0.4.1-macos-arm64.zip` and `SHA256SUMS`, with numeric bundle version `0.4.1`, build `1`, and exact release identity `0.4.1`. Only `0.1.0`, `0.2.0`, `0.2.1`, `0.3.0`, `0.3.1`, `0.3.2`, `0.4.0`, `0.4.1`, `0.5.0`, `0.5.1`, `0.6.0` and `0.7.0` cores with optional validated ASCII SemVer prereleases are supported, with a 128-byte label limit; `v` prefixes and build metadata are rejected. Stable packaging uses the same pinned runtime and ad-hoc signing checks, not Developer ID signing or notarization, and does not imply publication.

Output goes under the ignored `macos/CopilotAgentsMonitoring/build/releases/` directory. Packaging checks the bundle, arm64 executable, macOS 13 deployment minimum, license notices, and signature. It is not a GUI or privacy-publication approval, nor a promise of byte-identical builds across toolchains.

## Privacy and local data

- Reads only allowlisted Copilot log files under `~/.copilot/session-state/` and `~/.copilot/otel/`, bounded session-name metadata, and the optional `~/.copilot-sessions` saved-name file. It does not scan arbitrary projects, read credentials, or modify source logs.
- Optional; it only runs if the Copilot CLI loads it with your approval (the app's **Use the Copilot CLI native observer when connected** setting is on by default but only reads its feed and shows whether it is connected): the native Copilot CLI observer in [`integrations/copilot-extension/`](integrations/copilot-extension/README.md) writes private, bounded metadata files (fixed enums, timestamps, hashed identifiers and bounded token counts only) to `~/Library/Application Support/CopilotAgentsMonitoring/NativeFeed/`, which the app reads to show foreground/session idle and open `ask_user` questions more precisely, a separate "Observer now" line on observed sessions, and a separate, partial live token/context preview on the Tokens tab (only calls seen since the observer connected; never part of totals, billing or cost). Without it the pet uses session logs and says so. The packaged app places a small fixed loader entry once in your Copilot CLI user extension folder (`~/.copilot/extensions/agentic-watcher-observer/`, or a folder you choose on the Pets page); in each new Copilot session it loads, after verifying every byte, the observer bundled with the Agentic Watcher app that recorded itself when you opened it (never an older revision than one selected before), so app updates never change that folder (turning off **Automatic observer updates** pauses it and the pet uses session logs). The app never overwrites a copy it did not place without your explicit consent, never puts back a copy you deleted, never runs the extension or changes Copilot settings, experimental mode, trust or launch approvals by placing it, and uses no network for it. Copilot (CLI, or Copilot Desktop local sessions using the same Copilot folder) loads extensions only when experimental features and extensions are on: the explicit **Enable Observer Support…** action (Pets page, and the Getting Started & Help guide in the app's Settings window) turns on `experimental` and `extensions.enabled` in that folder's existing `settings.json` only after a confirmation that names the file and keys, keeping everything else byte for byte; it never restarts or launches Copilot or approves anything, and the CLI is not required. Updates and removal are explicit Pets-page actions (replaced or removed copies are kept whole in Agentic Watcher's data folder, never deleted; nothing is downgraded), and automatic setup can be turned off there.
- Raw events are parsed in bounded memory. Prompt excerpts, descriptions, assignments, and session titles used for display stay in memory and are not written to the app's history.
- Local history **does** persist session keys, model/agent/tool names, aggregate usage and billing, lifecycle timestamps/flags, hashed deduplication receipts, and ingestion cursors. It is not anonymous or encrypted history. It lives in `~/Library/Application Support/CopilotAgentsMonitoring/history.sqlite`; preferences are stored locally. Default retention is 180 days. Resetting history clears app history/cursors, not source logs; retained logs can be backfilled again.
- There is no telemetry upload. Network requests happen only when you press **Refresh** on the fallback-prices card (`https://models.dev/api.json`) or **Check for Updates** in Settings (`https://api.github.com/repos/a-wf/agentic-watcher/releases?per_page=30&page=1`), or, in the optional pet panel, **Look Up** and **Download & Add** for a Petdex pet (the fixed Petdex manifest and that pet's ZIP on `assets.petdex.dev`; see the [package README](macos/CopilotAgentsMonitoring/README.md#pet-optional-header-button)). No prompts, session/model IDs, usage data or installed version are sent. These use ephemeral sessions without cookies or credentials; servers still see connection information and standard HTTP headers (including app/system/locale information). There are no startup, scheduled, or background update/pricing requests. Browser links use your browser's separate privacy settings.
- Accepted refreshed prices are cached locally in `model-pricing.json` beside history and loaded offline on startup. Resetting history does not clear this separate price cache. Removing the app does not automatically remove history, preferences, or cached prices.

See the [package README](macos/CopilotAgentsMonitoring/README.md) for exact source restrictions, storage details, and accounting rules, and [third-party notices](macos/CopilotAgentsMonitoring/THIRD_PARTY_NOTICES.md) for models.dev attribution and the Petdex interoperability notice.

## Beta limitations

Log activity is **not proof of a live process**. State and usage reflect observed records, not a process inspector or live billing/quota API. Some event mappings remain candidate/unverified; missing fields remain unknown, and source coverage can be incomplete. Fallback prices are estimates, not official Copilot pricing.

The maintainer reports functional UI testing of popup pinning, multi-monitor/full-screen placement, and nested popovers; these are not covered by the core automated tests. Comprehensive keyboard and VoiceOver accessibility testing is not established, and fresh downloaded-app installation on other Macs has not been independently verified. No formal CPU, memory, or large-history benchmarks have been completed. Tests use synthetic fixtures and selected real logs have been inspected, but not every CLI version or event format has been validated. See the [package limitations](macos/CopilotAgentsMonitoring/README.md#known-limitations-and-open-unknowns).

## License

Original project code and documentation are available under the [MIT License](LICENSE), copyright 2026 Agentic Watcher contributors. Third-party material retains its own [notices](macos/CopilotAgentsMonitoring/THIRD_PARTY_NOTICES.md). The historical [reference-reuse assessment](docs/license-and-reuse.md) does not authorize copying reference implementations or assets.
