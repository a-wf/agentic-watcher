#!/bin/bash
set -euo pipefail

package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
app_name="Agentic Watcher.app"
app="$package_dir/build/$app_name"
destination=""
install=true
release_version=""
short_version="0.1.0"
llama_runtime=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dest)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "Error: --dest requires a directory." >&2
                exit 1
            fi
            destination="$2"
            shift 2
            ;;
        --no-install)
            install=false
            shift
            ;;
        --llama-runtime)
            # Optional: embed the pinned llama.cpp runtime archive (fetched
            # explicitly by scripts/fetch-llama-runtime.sh) for the integrated
            # pet-expression engine. Without it, that engine shows as
            # unavailable; the rest of the app is unchanged.
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "Error: --llama-runtime requires the pinned archive path." >&2
                exit 1
            fi
            if [[ ! -f "$2" ]]; then
                echo "Error: runtime archive not found: $2" >&2
                exit 1
            fi
            llama_runtime="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
            shift 2
            ;;
        --release-version)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "Error: --release-version requires 0.1.0[-PRERELEASE], 0.2.0[-PRERELEASE], 0.2.1[-PRERELEASE], 0.3.0[-PRERELEASE], 0.3.1[-PRERELEASE], 0.3.2[-PRERELEASE], 0.4.0[-PRERELEASE], 0.4.1[-PRERELEASE], 0.5.0[-PRERELEASE], 0.5.1[-PRERELEASE], 0.6.0[-PRERELEASE], 0.7.0[-PRERELEASE], 0.7.1[-PRERELEASE], 0.7.2[-PRERELEASE], 0.7.3[-PRERELEASE], 0.7.4[-PRERELEASE], 0.7.5[-PRERELEASE] or 0.8.0[-PRERELEASE]." >&2
                exit 1
            fi
            # Same explicitly supported cores and SemVer policy as package-release.sh.
            identifier='(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)'
            version_pattern="^0[.](1[.]0|2[.](0|1)|3[.](0|1|2)|4[.](0|1)|5[.](0|1)|6[.]0|7[.](0|1|2|3|4|5)|8[.]0)(-${identifier}([.]${identifier})*)?$"
            # Explicit ASCII makes the character count equal Swift's byte cap,
            # independent of the shell's locale.
            if [[ ! "$2" =~ $version_pattern || ${#2} -gt 128 ||
                  "$2" == *[!0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz.-]* ]]; then
                echo "Error: expected 0.1.0, 0.2.0, 0.2.1, 0.3.0, 0.3.1, 0.3.2, 0.4.0, 0.4.1, 0.5.0, 0.5.1, 0.6.0, 0.7.0, 0.7.1, 0.7.2, 0.7.3, 0.7.4, 0.7.5 or 0.8.0 with optional ASCII SemVer prerelease, at most 128 bytes (no v prefix or build metadata)." >&2
                exit 1
            fi
            release_version="$2"
            # Apple's short version is the numeric core, never a prerelease label.
            short_version="${release_version%%-*}"
            shift 2
            ;;
        *)
            echo "Usage: $0 [--dest DIR] [--no-install] [--release-version VERSION] [--llama-runtime ARCHIVE.zip]; VERSION: 0.1.0[-PRERELEASE], 0.2.0[-PRERELEASE], 0.2.1[-PRERELEASE], 0.3.0[-PRERELEASE], 0.3.1[-PRERELEASE], 0.3.2[-PRERELEASE], 0.4.0[-PRERELEASE], 0.4.1[-PRERELEASE], 0.5.0[-PRERELEASE], 0.5.1[-PRERELEASE], 0.6.0[-PRERELEASE], 0.7.0[-PRERELEASE], 0.7.1[-PRERELEASE], 0.7.2[-PRERELEASE], 0.7.3[-PRERELEASE], 0.7.4[-PRERELEASE], 0.7.5[-PRERELEASE] or 0.8.0[-PRERELEASE]" >&2
            exit 1
            ;;
    esac
done

cd "$package_dir"
# shellcheck source=observer-payload.sh
source "$package_dir/scripts/observer-payload.sh"
# Required license notice (models.dev catalog data, MIT); shipped in the app.
notice="$package_dir/THIRD_PARTY_NOTICES.md"
if [[ ! -f "$notice" ]]; then
    echo "Error: required license notice not found: $notice" >&2
    exit 1
fi
license="$package_dir/../../LICENSE"
if [[ ! -f "$license" ]]; then
    echo "Error: project license not found: $license" >&2
    exit 1
fi
icon="$package_dir/Assets/AppIcon.icns"
if [[ ! -s "$icon" ]]; then
    echo "Error: required app icon missing or empty: $icon" >&2
    exit 1
fi
observer_source="$(observer_source_dir "$package_dir")"
check_observer_sources "$observer_source" "$license"
# Experimental 3D pet: the vendored three.js files must match ThirdParty/three.pin
# (offline check; nothing is downloaded).
/bin/bash "$package_dir/scripts/verify-three-vendor.sh"
swift build -c release --product CopilotAgentsMonitoring
bin_path="$(swift build -c release --show-bin-path)"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin_path/CopilotAgentsMonitoring" "$app/Contents/MacOS/"
# Remove debug symbols/debug-map records (including absolute object paths) only
# from the bundled copy. Keep non-debug symbols; sign the modified binary below.
/usr/bin/strip -S "$app/Contents/MacOS/CopilotAgentsMonitoring"
for bundle in "$bin_path"/*.bundle; do
    [[ -e "$bundle" ]] || continue
    ditto "$bundle" "$app/Contents/Resources/$(basename "$bundle")"
done
# The app looks the 3D pet's page up in this SwiftPM resource bundle (either
# layout); without it only that optional feature reports its files missing.
pet3d_bundle="$app/Contents/Resources/CopilotAgentsMonitoring_CopilotAgentsMonitoring.bundle"
if [[ ! -f "$pet3d_bundle/Contents/Resources/Pet3D/index.html" && ! -f "$pet3d_bundle/Pet3D/index.html" ]]; then
    echo "Error: 3D pet resources missing from $pet3d_bundle" >&2
    exit 1
fi
cp "$notice" "$app/Contents/Resources/THIRD_PARTY_NOTICES.md"
cp "$license" "$app/Contents/Resources/LICENSE"
cp "$icon" "$app/Contents/Resources/AppIcon.icns"
# Canonical Copilot CLI observer implementation, the fixed loader entry,
# LICENSE and the revision/SHA-256 manifest, sealed by the (ad-hoc) signature
# below. Only the launched app may place the loader (with LICENSE) in the
# Copilot CLI's user extension folder and record this bundle as selected; it
# never runs either. This script never does, with or without --no-install.
# Installing replaces the app at the same path: until the new app has been
# opened once, the loader finds bytes it did not record and stays passive.
write_observer_payload "$observer_source" "$license" "$app/Contents/Resources"

/usr/libexec/PlistBuddy -c "Add :CFBundleName string Agentic Watcher" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string Agentic Watcher" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string com.a-wf.CopilotAgentsMonitoring" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string CopilotAgentsMonitoring" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon.icns" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundlePackageType string APPL" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $short_version" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string 1" "$app/Contents/Info.plist"
if [[ -n "$release_version" ]]; then
    /usr/libexec/PlistBuddy -c "Add :AgenticWatcherReleaseVersion string $release_version" "$app/Contents/Info.plist"
fi
/usr/libexec/PlistBuddy -c "Add :LSMinimumSystemVersion string 13.0" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :LSUIElement bool true" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :NSHighResolutionCapable bool true" "$app/Contents/Info.plist"
if [[ -n "$llama_runtime" ]]; then
    # Verified (pinned hash before extraction, slice, minimum, install name,
    # dependencies) and signed as a nested framework before the app is signed.
    /bin/bash "$package_dir/scripts/embed-llama-runtime.sh" "$llama_runtime" "$app"
fi
codesign --force --sign - "$app"

if "$install"; then
    if [[ -z "$destination" ]]; then
        if [[ -w /Applications ]]; then
            destination="/Applications"
        else
            destination="$HOME/Applications"
        fi
    fi
    mkdir -p "$destination"
    destination="$(cd "$destination" && pwd)"
    installed_app="$destination/$app_name"
    if [[ "$installed_app" == "$app" ]]; then
        echo "Error: destination is the bundle build directory." >&2
        exit 1
    fi
    executable="$installed_app/Contents/MacOS/CopilotAgentsMonitoring"
    if ps ax -o command= | awk -v exe="$executable" \
        '$0 == exe || index($0, exe " ") == 1 { found = 1 } END { exit !found }'; then
        echo "Note: quit the running installed app before launching the replacement."
    fi
    rm -rf "$installed_app"
    ditto "$app" "$installed_app"
    lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    if [[ -x "$lsregister" ]]; then
        "$lsregister" -f "$installed_app" || true
    fi
    app="$installed_app"
fi

echo "App: $app"
echo "Open with Spotlight or run: open \"$app\""
