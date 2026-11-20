# Shared helpers for the pinned llama.cpp runtime (sourced by
# fetch-llama-runtime.sh, embed-llama-runtime.sh and package-release.sh;
# not executable on its own). Requires `set -euo pipefail` and a `fail`
# function in the caller.

# Reads ThirdParty/llama-runtime.pin strictly: every required key exactly
# once, values from a fixed character set; nothing is evaluated.
load_llama_runtime_pin() {
    local pin="$1/ThirdParty/llama-runtime.pin"
    [[ -f "$pin" && ! -L "$pin" ]] || fail "Missing pin file: $pin"
    local key value line
    local keys=(LLAMA_RUNTIME_TAG LLAMA_RUNTIME_URL LLAMA_RUNTIME_ARCHIVE LLAMA_RUNTIME_SHA256
        LLAMA_RUNTIME_BYTES LLAMA_RUNTIME_LICENSE LLAMA_RUNTIME_XCFRAMEWORK LLAMA_RUNTIME_SLICE
        LLAMA_RUNTIME_MACOS_MIN LLAMA_RUNTIME_INSTALL_NAME LLAMA_RUNTIME_BUNDLE_ID LLAMA_RUNTIME_HEADER_SHA256)
    for key in "${keys[@]}"; do
        line="$(grep -E "^${key}=" "$pin" || true)"
        [[ -n "$line" && "$line" != *$'\n'* ]] || fail "Pin file must define $key exactly once."
        value="${line#*=}"
        [[ "$value" =~ ^[A-Za-z0-9@._:/+-]+$ ]] || fail "Invalid characters in $key."
        printf -v "$key" '%s' "$value"
    done
    [[ "$LLAMA_RUNTIME_SHA256" =~ ^[0-9a-f]{64}$ && "$LLAMA_RUNTIME_HEADER_SHA256" =~ ^[0-9a-f]{64}$ ]] ||
        fail "Pinned digests must be lowercase SHA-256."
    [[ "$LLAMA_RUNTIME_BYTES" =~ ^[1-9][0-9]*$ ]] || fail "Pinned size must be a positive integer."
    [[ "$LLAMA_RUNTIME_URL" == "https://github.com/ggml-org/llama.cpp/releases/download/$LLAMA_RUNTIME_TAG/$LLAMA_RUNTIME_ARCHIVE" ]] ||
        fail "Pinned URL must be the upstream release asset for the pinned tag."
    [[ "$LLAMA_RUNTIME_ARCHIVE" =~ ^[A-Za-z0-9._-]+[.]zip$ ]] || fail "Pinned archive name is invalid."
}

# Regular, non-symlink file with exactly the pinned size and SHA-256.
verify_llama_archive() {
    local file="$1"
    [[ -f "$file" && ! -L "$file" ]] || return 1
    [[ "$(stat -f %z "$file")" == "$LLAMA_RUNTIME_BYTES" ]] || return 1
    [[ "$(shasum -a 256 "$file" | awk '{ print $1 }')" == "$LLAMA_RUNTIME_SHA256" ]] || return 1
}

# Prints LC_BUILD_VERSION minimums (one per line) of a thin Mach-O.
llama_macho_minimums() {
    otool -l "$1" | awk '
        $1 == "cmd" { build = ($2 == "LC_BUILD_VERSION"); legacy = ($2 == "LC_VERSION_MIN_MACOSX") }
        (build && $1 == "minos") || (legacy && $1 == "version") { print $2 }
    '
}

# Checks an embedded, thin framework binary: arm64 only, pinned minimum,
# pinned install name, and only absolute Apple system dependencies.
verify_llama_binary() {
    local binary="$1" archs minimum identity deps dep
    [[ -f "$binary" && ! -L "$binary" ]] || fail "llama runtime binary missing or a symlink."
    archs="$(lipo -archs "$binary")"
    [[ "$archs" == arm64 ]] || fail "llama runtime must be arm64 only, got: $archs"
    minimum="$(llama_macho_minimums "$binary")"
    [[ "$minimum" == "$LLAMA_RUNTIME_MACOS_MIN" || "$minimum" == "$LLAMA_RUNTIME_MACOS_MIN.0" ]] ||
        fail "llama runtime minimum must be macOS $LLAMA_RUNTIME_MACOS_MIN, got: $minimum"
    identity="$(otool -D "$binary" | tail -n +2)"
    [[ "$identity" == "$LLAMA_RUNTIME_INSTALL_NAME" ]] || fail "Unexpected llama runtime install name: $identity"
    deps="$(otool -L "$binary" | tail -n +2 | awk '{ print $1 }')"
    while IFS= read -r dep; do
        [[ -z "$dep" || "$dep" == "$LLAMA_RUNTIME_INSTALL_NAME" ]] && continue
        [[ ( "$dep" == /System/Library/Frameworks/* || "$dep" == /usr/lib/* ) && "$dep" != *..* ]] ||
            fail "Unexpected llama runtime dependency: $dep"
    done <<< "$deps"
}
