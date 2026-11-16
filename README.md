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
2. Expand the ZIP and move **Agentic Watcher.app** into Applications.
3. Open the app. This beta is **ad-hoc signed, not Developer ID signed or notarized**. If Gatekeeper blocks it, use **System Settings → Privacy & Security → Open Anyway** only if you trust the release and its source. If that option is unavailable, stop rather than disabling security protections.

Fresh downloaded-app installation and Gatekeeper behavior on other Macs have not been independently verified. See the [beta release notes](docs/releases/v0.1.0-beta.1.md).

## Build from source

On an Apple Silicon Mac with macOS 13+ and a Swift 5.9+ toolchain (Xcode or Command Line Tools):

```sh
cd macos/CopilotAgentsMonitoring
./scripts/install-app.sh --no-install
open "build/Agentic Watcher.app"
```

Omit `--no-install` to install to `/Applications` (or `~/Applications` when needed); `--dest DIR` selects another directory. The script does not remove older differently named apps. SwiftPM product/module names and existing data locations retain `CopilotAgentsMonitoring` for compatibility.

To prepare the beta ZIP locally without installing or publishing:

```sh
./scripts/package-release.sh
```

Output goes under the ignored `macos/CopilotAgentsMonitoring/build/releases/` directory. Packaging checks the bundle, arm64 executable, macOS 13 deployment minimum, license notices, and signature. It is not a GUI or privacy-publication approval, nor a promise of byte-identical builds across toolchains.

## Privacy and local data

- Reads only allowlisted Copilot log files under `~/.copilot/session-state/` and `~/.copilot/otel/`, bounded session-name metadata, and the optional `~/.copilot-sessions` saved-name file. It does not scan arbitrary projects, read credentials, or modify source logs.
- Raw events are parsed in bounded memory. Prompt excerpts, descriptions, assignments, and session titles used for display stay in memory and are not written to the app's history.
- Local history **does** persist session keys, model/agent/tool names, aggregate usage and billing, lifecycle timestamps/flags, hashed deduplication receipts, and ingestion cursors. It is not anonymous or encrypted history. It lives in `~/Library/Application Support/CopilotAgentsMonitoring/history.sqlite`; preferences are stored locally. Default retention is 180 days. Resetting history clears app history/cursors, not source logs; retained logs can be backfilled again.
- There is no telemetry upload. The app's only network operation is an opt-in HTTPS GET to `https://models.dev/api.json` when you press **Refresh** on the fallback-prices card. No prompts, session/model IDs, or usage data are sent. The server still sees connection information and standard HTTP headers (including app/system/locale information). There are no startup, scheduled, or background pricing requests.
- Accepted refreshed prices are cached locally in `model-pricing.json` beside history and loaded offline on startup. Resetting history does not clear this separate price cache. Removing the app does not automatically remove history, preferences, or cached prices.

See the [package README](macos/CopilotAgentsMonitoring/README.md) for exact source restrictions, storage details, and accounting rules, and [third-party notices](macos/CopilotAgentsMonitoring/THIRD_PARTY_NOTICES.md) for models.dev attribution.

## Beta limitations

Log activity is **not proof of a live process**. State and usage reflect observed records, not a process inspector or live billing/quota API. Some event mappings remain candidate/unverified; missing fields remain unknown, and source coverage can be incomplete. Fallback prices are estimates, not official Copilot pricing.

The maintainer reports functional UI testing of popup pinning, multi-monitor/full-screen placement, and nested popovers; these are not covered by the core automated tests. Comprehensive keyboard and VoiceOver accessibility testing is not established, and fresh downloaded-app installation on other Macs has not been independently verified. No formal CPU, memory, or large-history benchmarks have been completed. Tests use synthetic fixtures and selected real logs have been inspected, but not every CLI version or event format has been validated. See the [package limitations](macos/CopilotAgentsMonitoring/README.md#known-limitations-and-open-unknowns).

## License

Original project code and documentation are available under the [MIT License](LICENSE), copyright 2026 Agentic Watcher contributors. Third-party material retains its own [notices](macos/CopilotAgentsMonitoring/THIRD_PARTY_NOTICES.md). The historical [reference-reuse assessment](docs/license-and-reuse.md) does not authorize copying reference implementations or assets.
