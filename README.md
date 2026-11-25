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

The no-argument default remains `0.1.0-beta.1`. To prepare [stable `0.4.1`](docs/releases/v0.4.1.md), pass `./scripts/package-release.sh 0.4.1`; it creates `macos/CopilotAgentsMonitoring/build/releases/v0.4.1/Agentic-Watcher-v0.4.1-macos-arm64.zip` and `SHA256SUMS`, with numeric bundle version `0.4.1`, build `1`, and exact release identity `0.4.1`. Only `0.1.0`, `0.2.0`, `0.2.1`, `0.3.0`, `0.3.1`, `0.3.2`, `0.4.0` and `0.4.1` cores with optional validated ASCII SemVer prereleases are supported, with a 128-byte label limit; `v` prefixes and build metadata are rejected. Stable packaging uses the same pinned runtime and ad-hoc signing checks, not Developer ID signing or notarization, and does not imply publication.

Output goes under the ignored `macos/CopilotAgentsMonitoring/build/releases/` directory. Packaging checks the bundle, arm64 executable, macOS 13 deployment minimum, license notices, and signature. It is not a GUI or privacy-publication approval, nor a promise of byte-identical builds across toolchains.

## Privacy and local data

- Reads only allowlisted Copilot log files under `~/.copilot/session-state/` and `~/.copilot/otel/`, bounded session-name metadata, and the optional `~/.copilot-sessions` saved-name file (plus, only with the optional copilot-s card enabled, the per-launch files in `~/.copilot/copilot-s-rtk-export/v1/runs/`; see below). It does not scan arbitrary projects, read credentials, or modify source logs.
- Raw events are parsed in bounded memory. Prompt excerpts, descriptions, assignments, and session titles used for display stay in memory and are not written to the app's history.
- Local history **does** persist session keys, model/agent/tool names, aggregate usage and billing, lifecycle timestamps/flags, hashed deduplication receipts, and ingestion cursors. It is not anonymous or encrypted history. It lives in `~/Library/Application Support/CopilotAgentsMonitoring/history.sqlite`; preferences are stored locally. Default retention is 180 days. Resetting history clears app history/cursors, not source logs; retained logs can be backfilled again.
- There is no telemetry upload. Network requests happen only when you press **Refresh** on the fallback-prices card (`https://models.dev/api.json`) or **Check for Updates** in Settings (`https://api.github.com/repos/a-wf/agentic-watcher/releases?per_page=30&page=1`), or, in the optional pet panel, **Look Up** and **Download & Add** for a Petdex pet (the fixed Petdex manifest and that pet's ZIP on `assets.petdex.dev`; see the [package README](macos/CopilotAgentsMonitoring/README.md#pet-optional-header-button)). No prompts, session/model IDs, usage data or installed version are sent. These use ephemeral sessions without cookies or credentials; servers still see connection information and standard HTTP headers (including app/system/locale information). There are no startup, scheduled, or background update/pricing requests. Browser links use your browser's separate privacy settings.
- Accepted refreshed prices are cached locally in `model-pricing.json` beside history and loaded offline on startup. Resetting history does not clear this separate price cache. Removing the app does not automatically remove history, preferences, or cached prices.

See the [package README](macos/CopilotAgentsMonitoring/README.md) for exact source restrictions, storage details, and accounting rules, and [third-party notices](macos/CopilotAgentsMonitoring/THIRD_PARTY_NOTICES.md) for models.dev attribution and the Petdex interoperability notice.

## Optional: copilot-s RTK per-launch publications

Agentic Watcher works on its own; this integration is optional and off by default. Launches started with `copilot-s --rtk` from the public [copilot-s toolkit](https://github.com/a-wf/copilot-workbench) record RTK statistics in a **private per-launch database**, so the optional global RTK card (RTK's default history) does not show them. The toolkit now publishes small numeric per-launch files **automatically**; there is no export command to run and no read button.

1. Use an up-to-date copilot-s and launch with `copilot-s --rtk` as usual. While a launch runs, its own publisher refreshes `~/.copilot/copilot-s-rtk-export/v1/runs/<run-id>.json` about every 30 s; when the launch finalizes, the stored final figures replace it; recently finalized launches (up to 14 days) are backfilled automatically when copilot-s starts a launch.
2. In Agentic Watcher, enable **Settings › copilot-s RTK per-launch card (Tokens › Home)**. While enabled — including at app start — the card stays current on its own.

- **Source and privacy:** only while the card is enabled, the app lists `~/.copilot/copilot-s-rtk-export/v1/runs/` and reads `<run-id>.json` files there (each folder below home owned by you and not group/world-writable, no symlinks, regular single-link files owned by you, at most 16 KiB each and the newest 256 files; a missing folder is simply "no publications yet") on its own background queue: immediately, when the folder changes, and at least every 15 s. Unchanged files are not re-read. Everything stays in memory. It never opens toolkit run records, private RTK databases or raw folders, and runs nothing (no RTK, no toolkit command). While the setting is off, nothing there is read.
- **Times:** the card keeps the Watcher's check time and file read time separate from each launch's publish time and RTK measurement time, and labels missing, invalid, expired, unavailable and "none recorded" data explicitly (never as zero).
- **Accounting separation:** per-launch RTK estimates are never added to Copilot tokens or costs, never summed across launches, sessions or resumes, and carry no cost or billing claim. The global RTK card remains usable on its own.
- **Attribution limits:** a session shows an `RTK launch linked` badge only when a *current* publication proves that a specific launch ran in that exact session and the latest check succeeded. Current means: a not-yet-finalized launch published within the last 2 minutes, or a finalized launch finalized within the last 24 hours (with up to 5 minutes of clock skew tolerated); a deleted, refused or expired publication removes the badge. Proof is limited to a launcher-recorded resume of that session or a single conversation in the launch's own telemetry, consistent with its own hook evidence; directory discovery, times or "the latest" never link a session. The badge is not proof that any process is still running, and it does not mean the whole session, its other launches or its sub-agents used RTK. Without proof, session and sub-agent rows show nothing RTK-related; sub-agents are never marked.
- **Limitations:** a launch that was already running from an older copilot-s does not publish while it runs (reopen or resume it through the updated launcher); it is published once finalized and backfilled. New (non-resume) launches whose finalized record stores directory discovery as its session basis are published with session link `unknown` once finalized, so their badge ends at finalization.

See the [package README](macos/CopilotAgentsMonitoring/README.md#tokens-tab-usage-records-only) for the exact contract and limits, and the toolkit README for the producer.

## Beta limitations

Log activity is **not proof of a live process**. State and usage reflect observed records, not a process inspector or live billing/quota API. Some event mappings remain candidate/unverified; missing fields remain unknown, and source coverage can be incomplete. Fallback prices are estimates, not official Copilot pricing.

The maintainer reports functional UI testing of popup pinning, multi-monitor/full-screen placement, and nested popovers; these are not covered by the core automated tests. Comprehensive keyboard and VoiceOver accessibility testing is not established, and fresh downloaded-app installation on other Macs has not been independently verified. No formal CPU, memory, or large-history benchmarks have been completed. Tests use synthetic fixtures and selected real logs have been inspected, but not every CLI version or event format has been validated. See the [package limitations](macos/CopilotAgentsMonitoring/README.md#known-limitations-and-open-unknowns).

## License

Original project code and documentation are available under the [MIT License](LICENSE), copyright 2026 Agentic Watcher contributors. Third-party material retains its own [notices](macos/CopilotAgentsMonitoring/THIRD_PARTY_NOTICES.md). The historical [reference-reuse assessment](docs/license-and-reuse.md) does not authorize copying reference implementations or assets.
