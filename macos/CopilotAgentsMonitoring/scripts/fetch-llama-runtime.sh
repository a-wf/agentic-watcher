#!/bin/bash
set -euo pipefail

# Developer-only, explicit fetch of the pinned llama.cpp runtime archive for
# the optional integrated pet-expression engine. Never run by the app, the
# installer or the tests. Downloads exactly LLAMA_RUNTIME_URL from
# ThirdParty/llama-runtime.pin (HTTPS only, bounded size/time, no netrc or
# curlrc) into a private temporary file, verifies the pinned size and SHA-256,
# and only then keeps it as build/third-party/<archive>. Nothing is extracted
# or executed here; embedding is scripts/embed-llama-runtime.sh.

fail() {
    echo "Error: $*" >&2
    exit 1
}

[[ $# -eq 0 ]] || fail "Usage: $0"
package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=llama-runtime-pin.sh
source "$package_dir/scripts/llama-runtime-pin.sh"
load_llama_runtime_pin "$package_dir"

cache_dir="$package_dir/build/third-party"
archive="$cache_dir/$LLAMA_RUNTIME_ARCHIVE"
mkdir -p "$cache_dir"
chmod 700 "$cache_dir"
[[ -d "$cache_dir" && ! -L "$cache_dir" ]] || fail "Cache folder is not a private directory: $cache_dir"

if verify_llama_archive "$archive"; then
    echo "Already present and verified: $archive"
    exit 0
fi
if [[ -e "$archive" || -L "$archive" ]]; then
    fail "An unverified file is in the way: $archive. Remove it, then run this again."
fi

partial="$(mktemp "$cache_dir/.download.XXXXXX")"
trap 'rm -f "$partial"' EXIT
echo "Fetching llama.cpp $LLAMA_RUNTIME_TAG ($LLAMA_RUNTIME_BYTES bytes, $LLAMA_RUNTIME_LICENSE)..."
curl -q --fail --silent --show-error --location \
    --proto '=https' --proto-redir '=https' --max-redirs 5 --no-netrc \
    --max-filesize "$LLAMA_RUNTIME_BYTES" --connect-timeout 30 --max-time 1800 \
    --output "$partial" "$LLAMA_RUNTIME_URL"
verify_llama_archive "$partial" ||
    fail "The download does not match the pinned size and SHA-256; it was discarded."
mv -n "$partial" "$archive"
trap - EXIT
verify_llama_archive "$archive" || fail "Stored archive failed verification."
echo "Verified: $archive"
