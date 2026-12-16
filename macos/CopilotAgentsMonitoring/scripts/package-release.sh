#!/bin/bash
set -euo pipefail

fail() {
    echo "Error: $*" >&2
    exit 1
}

# Deliberately tied to explicitly supported numeric bundle versions/build.
version="${1-0.1.0-beta.1}"
[[ $# -le 1 ]] || fail "Usage: $0 [VERSION]; VERSION: 0.1.0[-PRERELEASE], 0.2.0[-PRERELEASE], 0.2.1[-PRERELEASE], 0.3.0[-PRERELEASE], 0.3.1[-PRERELEASE], 0.3.2[-PRERELEASE], 0.4.0[-PRERELEASE], 0.4.1[-PRERELEASE], 0.5.0[-PRERELEASE], 0.5.1[-PRERELEASE], 0.6.0[-PRERELEASE], 0.7.0[-PRERELEASE], 0.7.1[-PRERELEASE], 0.7.2[-PRERELEASE], 0.7.3[-PRERELEASE], 0.7.4[-PRERELEASE], 0.7.5[-PRERELEASE], 0.8.0[-PRERELEASE], 0.8.1[-PRERELEASE], 0.8.2[-PRERELEASE], 0.8.3[-PRERELEASE] or 0.9.0[-PRERELEASE] (default: 0.1.0-beta.1)"
identifier='(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)'
version_pattern="^0[.](1[.]0|2[.](0|1)|3[.](0|1|2)|4[.](0|1)|5[.](0|1)|6[.]0|7[.](0|1|2|3|4|5)|8[.](0|1|2|3)|9[.]0)(-${identifier}([.]${identifier})*)?$"
# Match ReleaseVersion's 128-byte cap before any build/output side effects.
# Explicit ASCII makes the character count a byte count in every locale.
[[ "$version" =~ $version_pattern && ${#version} -le 128 &&
   "$version" != *[!0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz.-]* ]] ||
    fail "Expected 0.1.0, 0.2.0, 0.2.1, 0.3.0, 0.3.1, 0.3.2, 0.4.0, 0.4.1, 0.5.0, 0.5.1, 0.6.0, 0.7.0, 0.7.1, 0.7.2, 0.7.3, 0.7.4, 0.7.5, 0.8.0, 0.8.1, 0.8.2, 0.8.3 or 0.9.0 with an optional ASCII SemVer prerelease, at most 128 bytes (no v prefix or build metadata)."
# Derive Apple's numeric short version only after validating the release label.
short_version="${version%%-*}"
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] ||
    fail "Package this release on a native Apple Silicon Mac (not under Rosetta)."

package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
repo_dir="$(cd "$package_dir/../.." && pwd)"
# shellcheck source=llama-runtime-pin.sh
source "$package_dir/scripts/llama-runtime-pin.sh"
# shellcheck source=observer-payload.sh
source "$package_dir/scripts/observer-payload.sh"
observer_source="$(observer_source_dir "$package_dir")"
load_llama_runtime_pin "$package_dir"
# Releases require the pinned llama.cpp runtime for the integrated pet engine.
# It is fetched only explicitly (scripts/fetch-llama-runtime.sh), never here.
llama_archive="$package_dir/build/third-party/$LLAMA_RUNTIME_ARCHIVE"
verify_llama_archive "$llama_archive" ||
    fail "Missing or unverified $llama_archive. Run scripts/fetch-llama-runtime.sh first (explicit developer download)."
app_name="Agentic Watcher.app"
app="$package_dir/build/$app_name"
release_root="$package_dir/build/releases"
release_dir="$release_root/v$version"
archive="Agentic-Watcher-v$version-macos-arm64.zip"
[[ ! -e "$release_dir" && ! -L "$release_dir" ]] ||
    fail "Release output already exists: $release_dir. Move it aside before packaging again."

# Reuse the existing native-host build/bundle/signing path; never install.
/bin/bash "$package_dir/scripts/install-app.sh" --no-install --release-version "$version" \
    --llama-runtime "$llama_archive"

plist="$app/Contents/Info.plist"
binary="$app/Contents/MacOS/CopilotAgentsMonitoring"
[[ -d "$app" && ! -L "$app" && -f "$binary" && ! -L "$binary" ]] ||
    fail "Expected a freshly built app and executable."
plutil -lint "$plist"
expect_plist() {
    local actual
    actual="$(/usr/libexec/PlistBuddy -c "Print :$1" "$plist")"
    [[ "$actual" == "$2" ]] || fail "Unexpected $1: $actual (expected $2)."
}
expect_plist CFBundleName "Agentic Watcher"
expect_plist CFBundleExecutable CopilotAgentsMonitoring
expect_plist CFBundlePackageType APPL
expect_plist CFBundleShortVersionString "$short_version"
expect_plist CFBundleVersion 1
expect_plist AgenticWatcherReleaseVersion "$version"
expect_plist LSMinimumSystemVersion 13.0
[[ "$(lipo -archs "$binary")" == arm64 ]] || fail "Executable must contain arm64 only."
minimum="$(otool -l "$binary" | awk '
    $1 == "cmd" { build = ($2 == "LC_BUILD_VERSION"); legacy = ($2 == "LC_VERSION_MIN_MACOSX") }
    (build && $1 == "minos") || (legacy && $1 == "version") { print $2 }
')"
[[ "$minimum" == 13.0 || "$minimum" == 13.0.0 ]] ||
    fail "Executable deployment minimum must be macOS 13.0, got: $minimum"
# The executable never links the llama runtime, and FoundationModels (macOS
# 26+) may only be a weak dependency, so the app still launches on macOS 13.
if otool -L "$binary" | grep -q "llama.framework"; then
    fail "The executable must not link the llama runtime."
fi
strong_models="$(otool -l "$binary" | awk '
    $1 == "cmd" { strong = ($2 == "LC_LOAD_DYLIB" || $2 == "LC_REEXPORT_DYLIB") }
    strong && $1 == "name" && $2 ~ /FoundationModels/ { print $2 }
')"
[[ -z "$strong_models" ]] || fail "FoundationModels must be weak-linked, got a required load: $strong_models"

# Required embedded runtime (embedding itself already passed the pinned-hash,
# xcframework, header-hash and compile-time bridge ABI checks in
# scripts/embed-llama-runtime.sh, or install-app.sh failed above): exact private
# layout, arm64-only pinned slice,
# minimum macOS, install name, system-only dependencies and a valid signature.
llama_framework="$app/Contents/Frameworks/llama.framework"
for path in "$app/Contents/Frameworks" "$llama_framework" "$llama_framework/Versions" "$llama_framework/Versions/A"; do
    [[ -d "$path" && ! -L "$path" ]] || fail "Embedded llama runtime layout is wrong: $path"
done
verify_llama_binary "$llama_framework/Versions/A/llama"
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$llama_framework/Versions/A/Resources/Info.plist")" == "$LLAMA_RUNTIME_BUNDLE_ID" ]] ||
    fail "Embedded llama runtime has an unexpected bundle identifier."
[[ -z "$(find "$app/Contents/Frameworks" -mindepth 1 -maxdepth 1 ! -name llama.framework)" ]] ||
    fail "Unexpected items in Contents/Frameworks."
codesign --verify --strict --verbose=2 "$llama_framework"
grep -q "^## llama.cpp" "$package_dir/THIRD_PARTY_NOTICES.md" || fail "THIRD_PARTY_NOTICES.md lacks the llama.cpp notice."
grep -q "^## Qwen2.5" "$package_dir/THIRD_PARTY_NOTICES.md" || fail "THIRD_PARTY_NOTICES.md lacks the Qwen model notice."

for notice in LICENSE THIRD_PARTY_NOTICES.md; do
    bundled="$app/Contents/Resources/$notice"
    [[ -s "$bundled" && ! -L "$bundled" ]] || fail "Missing bundled $notice."
done
cmp "$repo_dir/LICENSE" "$app/Contents/Resources/LICENSE"
cmp "$package_dir/THIRD_PARTY_NOTICES.md" "$app/Contents/Resources/THIRD_PARTY_NOTICES.md"
# The bundled Copilot CLI observer: exactly the canonical implementation
# files, the fixed loader (loader.mjs), the project LICENSE and the expected
# manifest; nothing else. (Placing it into a
# Copilot folder is only ever done by the launched app, never here.)
verify_observer_payload "$app/Contents/Resources/CopilotObserver" "$observer_source" "$repo_dir/LICENSE" ||
    fail "Bundled observer payload check failed."
codesign --verify --deep --strict --verbose=2 "$app"
signature="$(codesign -d --verbose=4 "$app" 2>&1)"
[[ "$signature" == *"Signature=adhoc"* ]] || fail "Expected the installer's ad-hoc signature."

# The ZIP has exactly the generated app as its top-level payload, never the
# checkout, Application Support, preferences, logs, or the build directory.
mkdir -p "$release_root"
staging="$(mktemp -d "$release_root/.package.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
ditto -c -k --sequesterRsrc --keepParent "$app" "$staging/$archive"
# Check the real ZIP as a user gets it: extract it aside, then verify the
# observer payload and the signature of the extracted app.
extracted="$(mktemp -d "$release_root/.verify.XXXXXX")"
trap 'rm -rf "$staging" "$extracted"' EXIT
ditto -x -k "$staging/$archive" "$extracted"
[[ -z "$(find "$extracted" -mindepth 1 -maxdepth 1 ! -name "$app_name" ! -name __MACOSX)" ]] ||
    fail "The ZIP must contain only $app_name at its top level."
verify_observer_payload "$extracted/$app_name/Contents/Resources/CopilotObserver" "$observer_source" "$repo_dir/LICENSE" ||
    fail "Observer payload check failed in the extracted ZIP."
codesign --verify --deep --strict --verbose=2 "$extracted/$app_name"
rm -rf "$extracted"
trap 'rm -rf "$staging"' EXIT
(
    cd "$staging"
    shasum -a 256 "$archive" > SHA256SUMS
)
mv "$staging" "$release_dir"
trap - EXIT
echo "Archive: $release_dir/$archive"
echo "Checksums: $release_dir/SHA256SUMS"
echo "Bundle version: $short_version (build 1); release label: v$version"
echo "Ad-hoc signed only; no installation, notarization, or publication performed."
