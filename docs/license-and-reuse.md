# Token Monitor: license and reuse evidence

## Scope and decision

Evidence inspected on **2026-11-04**, exclusively in `a-wf/token-monitor` at
commit **`f45678354f457df67346e7426878984191b04c1e`** (package version **0.55.0**).
Links below are immutable source references, not statements about later releases.
This is a bounded documentary review for the [feature inventory](feature-inventory.md),
**not legal advice, a legal guarantee, or a complete dependency/asset audit**.

The proposed product will be independently and originally implemented. Do not copy
reference source, prose, code structure, translations, screenshots, icons, or other
assets. No dependency was selected or installed by this review. This historical
review did not choose this repository's license; the owner has since approved
the root [MIT License](../LICENSE) for the original project. This does not clear
reference material for reuse. See also the app's
[third-party notices](../macos/CopilotAgentsMonitoring/THIRD_PARTY_NOTICES.md). A source
license does not establish rights to trademarks, third-party material, service
access, or personal data.

Only the designated reference repository was inspected. Other repositories named
by its metadata were **not accessed**. No installed packages, release binaries,
local reference checkout, credentials, or personal logs were inspected.

## Evidence register

| Component / exact pin | Inspected evidence | Finding and notice/reuse consequence |
|---|---|---|
| Root source and documentation, 0.55.0 at the commit above | [`LICENSE`, entire text][license]; [`package.json`, `license`, `author`, `repository`][package] | Root text is MIT, copyright **2026 Javis**. If copies or substantial portions were ever reused, retain the copyright and permission notice, including the warranty/liability disclaimer. Package metadata agrees on MIT but names a different upstream repository; it is not proof of authorship of every file. Current decision: original implementation, no copying. |
| JavaScript application and build scripts at the same commit | [`package.json`, `main`, `build.files`, `asarUnpack`][package]; [`scripts/ensure-vendored-tokscale.js`, `ensureVendoredTokscale`][ensure] | Root MIT is the observed repository-level license, not a blanket grant over dependencies or downloaded binaries. Build inclusion patterns include runtime packages and assets. Re-review exact files and packaged output before any future reuse. |
| Copilot quota adapter at the same commit | [`src/shared/providers/copilot/limits.js`, opening comment][copilot-limits] | Header says its device-flow token approach matches the CodexBar implementation on which the feature was based. That is a provenance lead, not evidence of copied code or a verified third-party license. External source/notice obligations remain unestablished; no external repository was accessed. Independently implement only a permitted integration; do not transplant this adapter. |
| Native Swift widget at the same commit | [`native/macos/TokenMonitorWidget/TokenMonitorWidget.swift`, imports and widget definitions][swift]; [`native/macos/TokenMonitorWidget.xcodeproj/project.pbxproj`, framework/resource/source phases and build configurations][xcode] | Inspected Swift file has no separate license header; inspected project links Apple SwiftUI/WidgetKit and packages localization/resources. No separate native license was supplied by these inspected files. Treat root MIT as repository-level evidence only, not clearance for Apple SDKs, system symbols, translations, or distribution. Verify applicable SDK and signing terms if independently building a native app. |
| Tokscale npm layer, **4.15.1** | [`package-lock.json`, `packages["node_modules/tokscale"]`, `@tokscale/cli` and platform entries][lock] | Lock metadata declares MIT for these entries. Actual package license texts, bundled native libraries, Rust/transitive notices, and binary contents were not available within the inspected evidence. **Blocked for reuse clearance**; a lockfile label alone is insufficient. |
| Configured bundled collector binary override: base **4.15.1**, source **`9be54778c53bb3345a892422bfcb56cefc3ea8fb`**, release **`token-monitor-9be54778`** | [`scripts/vendor/tokscale.json`, `mode`, `commit`, `baseVersion`, `releaseTag`, `platforms`][vendor]; [`scripts/vendoredTokscale.js`, `manifestMode`, `resolveInstalledPackageVersion`][vendor-helper]; [`scripts/ensure-vendored-tokscale.js`, `downloadAsset`, `verifySha256`, `ensureVendoredTokscale`][ensure] | `mode` is `override`: a downloaded fork binary replaces the npm binary after version/hash checks. Manifest records per-platform SHA-256 values, including macOS arm64/x64, Windows, Linux and Android. This is a distinct provenance layer, **not simply stock npm 4.15.1**. The manifest's fork/upstream names are pointers, not inspected license evidence. Checksums prove expected bytes, not licensing. **Blocked**: obtain license/NOTICE bundle and dependency provenance for that exact override before contemplating redistribution. No binary was downloaded or executed here. |
| Runtime collector downloads, version unknown | [`src/shared/tokscaleUpdater.js`, `fetchLatestMetadata`, `getTokscaleStatus`, `downloadFromNpm`, `resetToBundled`][updater] | Runtime can select a downloaded npm platform binary rather than bundled bytes. This is source behavior at the pinned application commit, not an inspected installed version. Any future reuse/distribution review must pin the actual selected package/version/integrity and obtain its notices; the manifest pin does not clear later downloads. |
| Copilot/provider/platform icons and application branding at the reference commit | [`assets/icons/copilot.svg`, entire SVG][copilot-icon]; [`assets/icons/`, directory listing][icons]; [`package.json`, icon paths and `build.files`][package] | Copilot SVG contains a title and path but no embedded copyright/license/attribution. Directory includes provider/platform logos; root listing also includes app PNGs. Visual provenance, brand permissions, and any separate upstream attribution were **not established**. Do not copy them or assume root MIT clears third-party marks. Use original branding; review any later nominative brand usage separately. Binary PNG contents were not inspected. |
| Native resources and fonts at the reference commit | [`native/macos/TokenMonitorWidget/Assets.xcassets`, directory listing][native-assets]; [`project.pbxproj`, resources][xcode]; [`src/shared/fontSettings.js`, defaults and presets][fonts] | Inspected asset catalog listing contains `Contents.json`; project includes `Localizable.xcstrings`. Font code names system/fallback font families and accepts CSS family preferences; it does not establish font-file redistribution rights. Do not transplant translations, system font files or Apple artwork. This is not an exhaustive asset census. |

## Dependency metadata, not dependency clearance

The following exact resolutions and **declared** license labels come from
[`package-lock.json`, lockfileVersion 3, individual `packages["node_modules/…"]` entries][lock],
not from package license texts. [`package.json`, `dependencies`/`devDependencies`][package]
distinguishes runtime and tooling requirements. These are reference dependencies,
**not recommendations for this project's provisional architecture**.

| Layer | Package | Locked version | Declared license |
|---|---|---|---|
| Runtime | `@xhayper/discord-rpc` | 1.3.4 | ISC |
| Runtime | `chokidar` | 4.0.3 | MIT |
| Runtime | `dotenv` | 17.4.2 | BSD-2-Clause |
| Runtime | `electron-updater` | 6.8.9 | MIT |
| Runtime | `koffi` | 3.1.5 | MIT |
| Runtime | `semver` | 7.8.5 | ISC |
| Runtime | `tar` | 7.5.22 | BlueOak-1.0.0 |
| Runtime | `tokscale` | 4.15.1 | MIT; override caveat above |
| Runtime | `undici` | 7.29.0 | MIT |
| Tooling | `@electron/osx-sign` | 1.3.3 | BSD-2-Clause |
| Tooling | `@eslint/compat` | 2.1.0 | Apache-2.0 |
| Tooling | `@eslint/js` | 10.0.1 | MIT |
| Tooling / shipped runtime | `electron` | 43.4.0 | MIT label does not cover all bundled components |
| Tooling | `electron-builder` | 26.15.3 | MIT |
| Tooling | `eslint` | 10.8.0 | MIT |
| Tooling | `globals` | 17.9.0 | MIT |

`@tokscale/cli` and its nine platform package entries also resolve to **4.15.1**
with MIT labels in the same lockfile. Platform-package availability does not prove
application support or license completeness.

The lockfile contains transitive labels including BSD-3-Clause, Apache-2.0,
Python-2.0, ISC, BlueOak-1.0.0, 0BSD, WTFPL, and dual-license expressions as well
as MIT. This pass did not clear every transitive package. Do not propagate the
root MIT label to that graph or conclude that all tooling ships in the application.
Electron's Chromium/Node/native payloads and the collector override require their
own exact-distribution notice review.

### Notice checklist if reuse is separately authorized later

These are review requirements, not a claim that the unseen package texts were verified:

- **MIT / ISC:** preserve the applicable copyright and permission text and
  disclaimers with redistributed material.
- **BSD-2-Clause / BSD-3-Clause:** preserve source notices; reproduce required
  notices/disclaimers with binary distributions; check the three-clause
  non-endorsement restriction where applicable.
- **Apache-2.0:** include the license, preserve applicable notices, inspect and
  carry required NOTICE content, identify modifications where required, and
  review patent/trademark provisions.
- **BlueOak, Python-2.0, 0BSD, WTFPL and dual expressions:** obtain exact texts
  before deciding obligations or selecting an offered license branch. Do not
  translate a short metadata label into a legal conclusion.
- **Native frameworks, brand assets, fonts, data/services:** check their separate
  terms; open-source permission is not service-access permission.
- Verify the actual installed and packaged graph, generated notices, resource
  provenance and binary license bundle at the chosen versions. An independent
  rewrite may still incur notices for dependencies it actually distributes.

## Unavailable evidence and smallest follow-up

GitHub MCP exposed the pinned repository files. A direct unauthenticated GitHub API
request returned 403; MCP access was sufficient for the evidence above. No feature
or license was inferred to compensate for that failure.

The remaining blocks are **package/distribution license texts**, **collector override
source/dependency license bundle**, and **asset-specific provenance/brand terms**.
The smallest useful evidence for a later reuse decision is the exact-version
LICENSE/NOTICE bundle or an owner-supplied redacted provenance manifest for the
specific dependency/file proposed for reuse, including the override commit and
platform hash when relevant. Broader repository access or personal logs are not
needed. Until then, leave clearance unestablished and reuse nothing.

This documentation does not authorize implementation, redistribution, adoption of
reference dependencies, or selection of this repository's license.

[license]: https://github.com/a-wf/token-monitor/blob/f45678354f457df67346e7426878984191b04c1e/LICENSE
[package]: https://github.com/a-wf/token-monitor/blob/f45678354f457df67346e7426878984191b04c1e/package.json
[lock]: https://github.com/a-wf/token-monitor/blob/f45678354f457df67346e7426878984191b04c1e/package-lock.json
[vendor]: https://github.com/a-wf/token-monitor/blob/f45678354f457df67346e7426878984191b04c1e/scripts/vendor/tokscale.json
[vendor-helper]: https://github.com/a-wf/token-monitor/blob/f45678354f457df67346e7426878984191b04c1e/scripts/vendoredTokscale.js
[ensure]: https://github.com/a-wf/token-monitor/blob/f45678354f457df67346e7426878984191b04c1e/scripts/ensure-vendored-tokscale.js
[swift]: https://github.com/a-wf/token-monitor/blob/f45678354f457df67346e7426878984191b04c1e/native/macos/TokenMonitorWidget/TokenMonitorWidget.swift
[xcode]: https://github.com/a-wf/token-monitor/blob/f45678354f457df67346e7426878984191b04c1e/native/macos/TokenMonitorWidget.xcodeproj/project.pbxproj
[copilot-icon]: https://github.com/a-wf/token-monitor/blob/f45678354f457df67346e7426878984191b04c1e/assets/icons/copilot.svg
[icons]: https://github.com/a-wf/token-monitor/tree/f45678354f457df67346e7426878984191b04c1e/assets/icons
[native-assets]: https://github.com/a-wf/token-monitor/tree/f45678354f457df67346e7426878984191b04c1e/native/macos/TokenMonitorWidget/Assets.xcassets
[fonts]: https://github.com/a-wf/token-monitor/blob/f45678354f457df67346e7426878984191b04c1e/src/shared/fontSettings.js
[copilot-limits]: https://github.com/a-wf/token-monitor/blob/f45678354f457df67346e7426878984191b04c1e/src/shared/providers/copilot/limits.js#L1-L5
[updater]: https://github.com/a-wf/token-monitor/blob/f45678354f457df67346e7426878984191b04c1e/src/shared/tokscaleUpdater.js
