#!/bin/bash
set -euo pipefail

fail() {
    echo "Error: $*" >&2
    exit 1
}

# Deliberately tied to the installer's numeric bundle version/build. A different
# release core requires an explicit installer/versioning change, not relabelling.
version="${1:-0.1.0-beta.1}"
[[ $# -le 1 ]] || fail "Usage: $0 [0.1.0[-PRERELEASE]]"
identifier='(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)'
version_pattern="^0[.]1[.]0(-${identifier}([.]${identifier})*)?$"
# Match ReleaseVersion's 128-byte cap before any build/output side effects.
# Explicit ASCII makes the character count a byte count in every locale.
[[ "$version" =~ $version_pattern && ${#version} -le 128 &&
   "$version" != *[!0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz.-]* ]] ||
    fail "Expected 0.1.0 with an optional ASCII SemVer prerelease, at most 128 bytes (no v prefix or build metadata)."
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] ||
    fail "Package this beta on a native Apple Silicon Mac (not under Rosetta)."

package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
repo_dir="$(cd "$package_dir/../.." && pwd)"
app_name="Agentic Watcher.app"
app="$package_dir/build/$app_name"
release_root="$package_dir/build/releases"
release_dir="$release_root/v$version"
archive="Agentic-Watcher-v$version-macos-arm64.zip"
[[ ! -e "$release_dir" && ! -L "$release_dir" ]] ||
    fail "Release output already exists: $release_dir. Move it aside before packaging again."

# Reuse the existing native-host build/bundle/signing path; never install.
/bin/bash "$package_dir/scripts/install-app.sh" --no-install --release-version "$version"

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
expect_plist CFBundleShortVersionString 0.1.0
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

for notice in LICENSE THIRD_PARTY_NOTICES.md; do
    bundled="$app/Contents/Resources/$notice"
    [[ -s "$bundled" && ! -L "$bundled" ]] || fail "Missing bundled $notice."
done
cmp "$repo_dir/LICENSE" "$app/Contents/Resources/LICENSE"
cmp "$package_dir/THIRD_PARTY_NOTICES.md" "$app/Contents/Resources/THIRD_PARTY_NOTICES.md"
codesign --verify --deep --strict --verbose=2 "$app"
signature="$(codesign -d --verbose=4 "$app" 2>&1)"
[[ "$signature" == *"Signature=adhoc"* ]] || fail "Expected the installer's ad-hoc signature."

# The ZIP has exactly the generated app as its top-level payload, never the
# checkout, Application Support, preferences, logs, or the build directory.
mkdir -p "$release_root"
staging="$(mktemp -d "$release_root/.package.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
ditto -c -k --sequesterRsrc --keepParent "$app" "$staging/$archive"
(
    cd "$staging"
    shasum -a 256 "$archive" > SHA256SUMS
)
mv "$staging" "$release_dir"
trap - EXIT
echo "Archive: $release_dir/$archive"
echo "Checksums: $release_dir/SHA256SUMS"
echo "Bundle version: 0.1.0 (build 1); release label: v$version"
echo "Ad-hoc signed only; no installation, notarization, or publication performed."
