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

The no-argument default remains `0.1.0-beta.1`. To prepare [stable `0.9.0`](docs/releases/v0.9.0.md), pass `./scripts/package-release.sh 0.9.0`; it creates `macos/CopilotAgentsMonitoring/build/releases/v0.9.0/Agentic-Watcher-v0.9.0-macos-arm64.zip` and `SHA256SUMS`, with numeric bundle version `0.9.0`, build `1`, and exact release identity `0.9.0`. Only `0.1.0`, `0.2.0`, `0.2.1`, `0.3.0`, `0.3.1`, `0.3.2`, `0.4.0`, `0.4.1`, `0.5.0`, `0.5.1`, `0.6.0`, `0.7.0`, `0.7.1`, `0.7.2`, `0.7.3`, `0.7.4`, `0.7.5`, `0.8.0`, `0.8.1`, `0.8.2`, `0.8.3` and `0.9.0` cores with optional validated ASCII SemVer prereleases are supported, with a 128-byte label limit; `v` prefixes and build metadata are rejected. Stable packaging uses the same pinned runtime and ad-hoc signing checks, not Developer ID signing or notarization, and does not imply publication.

Output goes under the ignored `macos/CopilotAgentsMonitoring/build/releases/` directory. Packaging checks the bundle, arm64 executable, macOS 13 deployment minimum, license notices, and signature. It is not a GUI or privacy-publication approval, nor a promise of byte-identical builds across toolchains.

## Privacy and local data

- Reads only allowlisted Copilot log files under `~/.copilot/session-state/` and `~/.copilot/otel/`, bounded session-name metadata, and the optional `~/.copilot-sessions` saved-name file. It does not scan arbitrary projects, read credentials, or modify source logs.
- The optional [Copilot observer](integrations/copilot-extension/README.md) writes private, bounded metadata (fixed enums, timestamps, hashed identifiers and bounded token counts) to `~/Library/Application Support/CopilotAgentsMonitoring/NativeFeed/`. Watcher can use it for more precise activity, a separate **Observer now** line on sessions, and a partial live preview on Tokens that is not part of totals, billing or history. The packaged app attempts to place a loader in the Copilot extension folder. Placement, Copilot settings and a live connection are separate. Turning off **Automatic observer updates** requests a managed-loader pause; it does not confirm that feed writes have stopped, and it does not affect standalone or user-managed copies. To stop Watcher reading the feed, turn off **Use the Copilot CLI native observer when connected** on Pets.
- **Enable Observer Support…** (Pets or Getting Started & Help) requires confirmation naming the existing Copilot settings file and proposed keys. Its scope is `experimental` and `extensions.enabled`, which can make other installed extensions eligible to load. It does not launch Copilot, approve an extension or override organization policies. Quit Copilot first as instructed, verify the result, and refer to the [observer guide](integrations/copilot-extension/README.md) for placement, update, removal and recovery details.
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
