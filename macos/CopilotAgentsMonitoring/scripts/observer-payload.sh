#!/bin/bash
# Bundled Copilot CLI observer payload (sourced by install-app.sh and
# package-release.sh; defines functions only and changes nothing by itself).
#
# The packaged app carries the canonical observer files in
# `Contents/Resources/CopilotObserver/` with the project LICENSE and a small
# manifest (payload revision + SHA-256 of every file). At launch the app may
# copy them into the Copilot CLI's user extension folder (see
# Sources/CAMCore/Pets/CopilotObserverDeployment.swift). These scripts never
# place anything in a Copilot folder and never run the extension.

# One package revision for the observer files. Bump it whenever any bundled
# observer file changes: the app offers an explicit update only for a higher
# revision and never downgrades.
OBSERVER_PAYLOAD_REVISION=1
OBSERVER_SOURCE_FILES=(extension.mjs observer-core.mjs feed-writer.mjs)
OBSERVER_PAYLOAD_FILES=(LICENSE extension.mjs feed-writer.mjs observer-core.mjs)

# observer_source_dir PACKAGE_DIR: the canonical extension folder.
observer_source_dir() {
    echo "$1/../../integrations/copilot-extension/agentic-watcher-observer"
}

# observer_manifest DIR: prints the manifest for the payload files in DIR.
observer_manifest() {
    local dir="$1" separator="" name sum
    printf '{"format":"agentic-watcher-observer-payload","version":1,"revision":%d,"files":{' \
        "$OBSERVER_PAYLOAD_REVISION"
    for name in "${OBSERVER_PAYLOAD_FILES[@]}"; do
        sum="$(shasum -a 256 "$dir/$name" | awk '{ print $1 }')"
        [[ "$sum" =~ ^[0-9a-f]{64}$ ]] || return 1
        printf '%s"%s":"%s"' "$separator" "$name" "$sum"
        separator=","
    done
    printf '}}\n'
}

# check_observer_sources SOURCE_DIR LICENSE: required regular, non-empty files.
check_observer_sources() {
    local source="$1" license="$2" name
    [[ -d "$source" && ! -L "$source" ]] || { echo "Error: observer source folder not found: $source" >&2; return 1; }
    for name in "${OBSERVER_SOURCE_FILES[@]}"; do
        [[ -f "$source/$name" && ! -L "$source/$name" && -s "$source/$name" ]] ||
            { echo "Error: observer source file missing: $source/$name" >&2; return 1; }
    done
    [[ -f "$license" && ! -L "$license" && -s "$license" ]] ||
        { echo "Error: project license not found: $license" >&2; return 1; }
}

# write_observer_payload SOURCE_DIR LICENSE RESOURCES_DIR: creates
# RESOURCES_DIR/CopilotObserver with exact copies and the manifest.
write_observer_payload() {
    local source="$1" license="$2" payload="$3/CopilotObserver" name
    check_observer_sources "$source" "$license" || return 1
    [[ ! -e "$payload" && ! -L "$payload" ]] || { echo "Error: observer payload already exists: $payload" >&2; return 1; }
    mkdir "$payload"
    for name in "${OBSERVER_SOURCE_FILES[@]}"; do
        cp "$source/$name" "$payload/$name"
    done
    cp "$license" "$payload/LICENSE"
    observer_manifest "$payload" > "$payload/manifest.json" || { echo "Error: could not hash the observer payload." >&2; return 1; }
    chmod 0755 "$payload"
    chmod 0644 "$payload"/*
}

# verify_observer_payload PAYLOAD_DIR SOURCE_DIR LICENSE: exact file set (no
# extras, links or subfolders), byte parity with the sources and the license,
# and the exact expected manifest.
verify_observer_payload() {
    local payload="$1" source="$2" license="$3" name expected actual
    [[ -d "$payload" && ! -L "$payload" ]] || { echo "Error: missing bundled observer payload: $payload" >&2; return 1; }
    expected="$(printf '%s\n' "${OBSERVER_PAYLOAD_FILES[@]}" manifest.json | LC_ALL=C sort)"
    actual="$(cd "$payload" && find . -mindepth 1 -print | sed 's|^\./||' | LC_ALL=C sort)"
    [[ "$actual" == "$expected" ]] || { echo "Error: unexpected bundled observer payload entries: $actual" >&2; return 1; }
    for name in "${OBSERVER_PAYLOAD_FILES[@]}" manifest.json; do
        [[ -f "$payload/$name" && ! -L "$payload/$name" ]] ||
            { echo "Error: bundled observer entry is not a regular file: $name" >&2; return 1; }
    done
    for name in "${OBSERVER_SOURCE_FILES[@]}"; do
        cmp -s "$source/$name" "$payload/$name" ||
            { echo "Error: bundled observer file differs from source: $name" >&2; return 1; }
    done
    cmp -s "$license" "$payload/LICENSE" || { echo "Error: bundled observer LICENSE differs from the project license." >&2; return 1; }
    [[ "$(cat "$payload/manifest.json")" == "$(observer_manifest "$payload")" ]] ||
        { echo "Error: bundled observer manifest is not the expected one." >&2; return 1; }
}
