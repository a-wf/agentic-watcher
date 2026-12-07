#!/bin/bash
# Verifies the vendored three.js files of the experimental 3D pet against
# ThirdParty/three.pin. Offline: never downloads anything.
#
#   scripts/verify-three-vendor.sh                  # vendored bytes == pin, Swift manifest == pin
#   scripts/verify-three-vendor.sh --tarball FILE   # also: FILE is the pinned npm tarball
#                                                   # (SHA-256 + sha512 integrity) and the vendored
#                                                   # files are byte-identical to its contents
#
# The tarball, if wanted, is obtained separately by the developer, e.g.
#   curl -fLo /tmp/three-0.187.0.tgz https://registry.npmjs.org/three/-/three-0.187.0.tgz
set -euo pipefail

package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pin="$package_dir/ThirdParty/three.pin"
vendor="$package_dir/Sources/CopilotAgentsMonitoring/Resources/Pet3D/vendor"
manifest="$package_dir/Sources/CopilotAgentsMonitoring/Pets/Pet3D/Pet3DResources.swift"
tarball=""

fail() { echo "verify-three-vendor: $*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --tarball)
            [[ $# -ge 2 && -f "$2" ]] || fail "--tarball requires an existing file."
            tarball="$2"
            shift 2
            ;;
        *) fail "usage: $0 [--tarball three-VERSION.tgz]" ;;
    esac
done

[[ -f "$pin" && ! -L "$pin" ]] || fail "missing pin file: $pin"

# Strict KEY=VALUE read; the pin is never sourced or evaluated.
pin_value() {
    local key="$1" line value
    line="$(grep -E "^${key}=" "$pin" || true)"
    [[ -n "$line" && "$(printf '%s\n' "$line" | wc -l | tr -d ' ')" == "1" ]] || fail "pin key $key missing or repeated"
    value="${line#*=}"
    [[ "$value" =~ ^[A-Za-z0-9.:/+=_-]+$ ]] || fail "pin key $key has an unexpected value"
    printf '%s' "$value"
}

sha256_of() { /usr/bin/shasum -a 256 "$1" | awk '{print $1}'; }
bytes_of() { /usr/bin/stat -f %z "$1"; }

check_file() {
    local file="$1" sha="$2" bytes="${3:-}"
    [[ -f "$file" && ! -L "$file" ]] || fail "missing or linked vendored file: $file"
    [[ "$(sha256_of "$file")" == "$sha" ]] || fail "SHA-256 mismatch: $file"
    if [[ -n "$bytes" ]]; then
        [[ "$(bytes_of "$file")" == "$bytes" ]] || fail "size mismatch: $file"
    fi
}

module_sha="$(pin_value THREE_MODULE_SHA256)"
core_sha="$(pin_value THREE_CORE_SHA256)"
license_sha="$(pin_value THREE_LICENSE_SHA256)"
check_file "$vendor/three.module.js" "$module_sha" "$(pin_value THREE_MODULE_BYTES)"
check_file "$vendor/three.core.js" "$core_sha" "$(pin_value THREE_CORE_BYTES)"
check_file "$vendor/LICENSE" "$license_sha"

# Exactly the expected files in vendor/ (nothing extra is bundled silently).
extra="$(find "$vendor" -mindepth 1 \( -type f -o -type l -o -type d \) \
    ! -name three.module.js ! -name three.core.js ! -name LICENSE -print)"
[[ -z "$extra" ]] || fail "unexpected entries in $vendor: $extra"

# Import shape the page relies on (ES module loaded through the pet3d scheme).
if grep -E "^import .* from '" "$vendor/three.module.js" | grep -vq "from './three.core.js';"; then
    fail "three.module.js imports something other than ./three.core.js"
fi
if grep -qE "^[[:space:]]*import[[:space:]]" "$vendor/three.core.js"; then
    fail "three.core.js has imports"
fi

# The runtime manifest pins the same bytes.
[[ -f "$manifest" ]] || fail "missing $manifest"
for sha in "$module_sha" "$core_sha"; do
    grep -q "\"$sha\"" "$manifest" || fail "Pet3DResources.swift does not pin $sha"
done

if [[ -n "$tarball" ]]; then
    [[ "$(sha256_of "$tarball")" == "$(pin_value THREE_TARBALL_SHA256)" ]] || fail "tarball SHA-256 mismatch"
    integrity="sha512-$(/usr/bin/openssl dgst -sha512 -binary "$tarball" | /usr/bin/base64)"
    [[ "$integrity" == "$(pin_value THREE_TARBALL_INTEGRITY)" ]] || fail "tarball sha512 integrity mismatch"
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    tar -xzf "$tarball" -C "$work" package/build/three.module.js package/build/three.core.js package/LICENSE
    cmp -s "$work/package/build/three.module.js" "$vendor/three.module.js" || fail "three.module.js differs from tarball"
    cmp -s "$work/package/build/three.core.js" "$vendor/three.core.js" || fail "three.core.js differs from tarball"
    cmp -s "$work/package/LICENSE" "$vendor/LICENSE" || fail "LICENSE differs from tarball"
    echo "verify-three-vendor: tarball matches pin and vendored files."
fi

echo "verify-three-vendor: OK (three $(pin_value THREE_VERSION))"
