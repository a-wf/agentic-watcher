#!/bin/bash
set -euo pipefail

# Embeds the pinned llama.cpp runtime into an assembled app bundle:
#   scripts/embed-llama-runtime.sh <llama-bXXXX-xcframework.zip> <App.app>
#
# 1. The archive must match the pinned size and SHA-256 (checked on a private
#    copy before anything is extracted).
# 2. Every ZIP entry must be inside the pinned xcframework folder (no absolute
#    or parent paths); extraction happens in a private temporary folder.
# 3. The xcframework must list exactly one plain macOS library with the pinned
#    identifier; its llama.h must match the pinned header hash and its
#    Info.plist the pinned bundle. Then the bridge's hand-transcribed ABI is
#    compiled (arm64, syntax-only, nothing linked or run) against that very
#    header by scripts/llama-abi-check.c: every struct size/alignment, field
#    offset/size/type, enumerator value, typedef and function signature the
#    bridge uses must match, or nothing is embedded.
# 4. Only the arm64 slice is embedded, after checking minimum macOS, install
#    name and system-only dependencies, as
#    Contents/Frameworks/llama.framework/Versions/A/{llama,Resources/Info.plist}
#    with the standard version symlinks; then the framework is ad-hoc signed.
# The app never links it: the bridge loads that exact path at run time.

fail() {
    echo "Error: $*" >&2
    exit 1
}

[[ $# -eq 2 ]] || fail "Usage: $0 <pinned-xcframework.zip> <App.app>"
input="$1"
app="$2"
package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=llama-runtime-pin.sh
source "$package_dir/scripts/llama-runtime-pin.sh"
load_llama_runtime_pin "$package_dir"
[[ -d "$app/Contents/MacOS" && ! -L "$app" ]] || fail "Not an assembled app bundle: $app"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
chmod 700 "$work"
verify_llama_archive "$input" || fail "Runtime archive does not match the pinned size and SHA-256: $input"
cp "$input" "$work/runtime.zip"
verify_llama_archive "$work/runtime.zip" || fail "Runtime archive changed while copying."

root="$LLAMA_RUNTIME_XCFRAMEWORK"
while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    case "$entry" in
        /*|../*|*/../*|*/..|..) fail "Unsafe path in runtime archive." ;;
    esac
    # Inside the pinned folder, or exactly one of its parent directory entries.
    [[ "$entry" == "$root/"* || "$entry" == "$root" || ( "$entry" == */ && "$root/" == "$entry"* ) ]] ||
        fail "Unexpected path in runtime archive."
done < <(zipinfo -1 "$work/runtime.zip")

mkdir "$work/extracted"
ditto -x -k "$work/runtime.zip" "$work/extracted"
xcframework="$work/extracted/$root"
[[ -d "$xcframework" && ! -L "$xcframework" ]] || fail "Pinned xcframework folder missing."
plist="$xcframework/Info.plist"
[[ -f "$plist" && ! -L "$plist" ]] || fail "xcframework Info.plist missing."

found=""
index=0
while plutil -extract "AvailableLibraries.$index" xml1 -o /dev/null "$plist" 2>/dev/null; do
    platform="$(plutil -extract "AvailableLibraries.$index.SupportedPlatform" raw -o - "$plist" 2>/dev/null || true)"
    variant="$(plutil -extract "AvailableLibraries.$index.SupportedPlatformVariant" raw -o - "$plist" 2>/dev/null || true)"
    if [[ "$platform" == macos && -z "$variant" ]]; then
        [[ -z "$found" ]] || fail "More than one macOS library in the xcframework."
        found="$index"
    fi
    index=$((index + 1))
    (( index <= 64 )) || fail "Too many xcframework libraries."
done
[[ -n "$found" ]] || fail "No macOS library in the xcframework."
identifier="$(plutil -extract "AvailableLibraries.$found.LibraryIdentifier" raw -o - "$plist")"
library="$(plutil -extract "AvailableLibraries.$found.LibraryPath" raw -o - "$plist")"
[[ "$identifier" == "$LLAMA_RUNTIME_SLICE" && "$library" == llama.framework ]] ||
    fail "Unexpected macOS library: $identifier/$library"

framework="$xcframework/$LLAMA_RUNTIME_SLICE/llama.framework"
version="$framework/Versions/A"
for path in "$xcframework/$LLAMA_RUNTIME_SLICE" "$framework" "$framework/Versions" "$version" "$version/Resources" "$version/Headers"; do
    [[ -d "$path" && ! -L "$path" ]] || fail "Unexpected framework layout."
done
header="$version/Headers/llama.h"
[[ -f "$header" && ! -L "$header" ]] || fail "Framework header missing."
[[ "$(shasum -a 256 "$header" | awk '{ print $1 }')" == "$LLAMA_RUNTIME_HEADER_SHA256" ]] ||
    fail "Framework llama.h does not match the pinned header (C bridge ABI)."

# Compile-time ABI proof (nothing is linked or run): the bridge's transcribed
# declarations, prefixed so they can coexist with the real ones, are compared
# with this framework's own headers field by field, enumerator by enumerator and
# function by function (scripts/llama-abi-check.c). Any mismatch stops here.
bridge_dir="$package_dir/Sources/CLlamaBridge"
abi_check="$package_dir/scripts/llama-abi-check.c"
for path in "$bridge_dir/llama_b12589_abi.h" "$bridge_dir/llama_b12589_abi_functions.h" "$abi_check"; do
    [[ -f "$path" && ! -L "$path" ]] || fail "ABI check input missing: $path"
done
abi_dir="$work/abi"
mkdir "$abi_dir"
sed -E 's/[[:<:]](llama_|LLAMA_|ggml_|GGML_)/awsub_\1/g' "$bridge_dir/llama_b12589_abi.h" > "$abi_dir/awsub_llama_b12589_abi.h"
if grep -Eq '(^|[^A-Za-z0-9_])(llama_|LLAMA_|ggml_|GGML_)' "$abi_dir/awsub_llama_b12589_abi.h"; then
    fail "ABI check: could not prefix every transcribed identifier."
fi
xcrun --sdk macosx clang -x c -std=gnu11 -fsyntax-only -arch arm64 -mmacosx-version-min="$LLAMA_RUNTIME_MACOS_MIN" \
    -Wno-deprecated-declarations \
    -I "$version/Headers" -I "$abi_dir" -I "$bridge_dir" \
    "$abi_check" || fail "The C bridge's transcribed llama.cpp ABI does not match the pinned framework headers."
echo "llama.cpp ABI check passed (structs, enums, typedefs and function signatures)."
framework_plist="$version/Resources/Info.plist"
[[ -f "$framework_plist" && ! -L "$framework_plist" ]] || fail "Framework Info.plist missing."
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$framework_plist")" == "$LLAMA_RUNTIME_BUNDLE_ID" &&
   "$(plutil -extract CFBundleExecutable raw -o - "$framework_plist")" == llama &&
   "$(plutil -extract CFBundlePackageType raw -o - "$framework_plist")" == FMWK ]] ||
    fail "Unexpected framework Info.plist."
binary="$version/llama"
[[ -f "$binary" && ! -L "$binary" ]] || fail "Framework binary missing."
lipo "$binary" -verify_arch arm64 || fail "Framework has no arm64 slice."
thin="$work/llama-arm64"
if [[ "$(lipo -archs "$binary")" == arm64 ]]; then
    cp "$binary" "$thin"
else
    lipo "$binary" -thin arm64 -output "$thin"
fi
verify_llama_binary "$thin"

destination="$app/Contents/Frameworks/llama.framework"
rm -rf "$destination"
mkdir -p "$destination/Versions/A/Resources"
cp "$thin" "$destination/Versions/A/llama"
cp "$framework_plist" "$destination/Versions/A/Resources/Info.plist"
chmod 755 "$destination/Versions/A/llama"
chmod 644 "$destination/Versions/A/Resources/Info.plist"
ln -s A "$destination/Versions/Current"
ln -s Versions/Current/llama "$destination/llama"
ln -s Versions/Current/Resources "$destination/Resources"
codesign --force --sign - --timestamp=none "$destination"
codesign --verify --strict --verbose=2 "$destination"
verify_llama_binary "$destination/Versions/A/llama"
echo "Embedded llama.cpp $LLAMA_RUNTIME_TAG (arm64, $LLAMA_RUNTIME_LICENSE): $destination"
