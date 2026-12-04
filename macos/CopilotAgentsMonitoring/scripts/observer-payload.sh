#!/bin/bash
# Bundled Copilot CLI observer payload (sourced by install-app.sh and
# package-release.sh; defines functions only and changes nothing by itself).
#
# The packaged app carries, in `Contents/Resources/CopilotObserver/`:
# - the observer implementation (`extension.mjs`, `feed-writer.mjs`,
#   `observer-core.mjs`, byte-identical to
#   integrations/copilot-extension/agentic-watcher-observer/), which stays
#   in the bundle: the fixed loader reads, verifies and imports it from
#   memory in each new Copilot session;
# - `loader.mjs` (integrations/copilot-extension/agentic-watcher-loader/
#   extension.mjs), the fixed entry the app may place once, with LICENSE, as
#   `<copilot home>/extensions/agentic-watcher-observer/extension.mjs`;
# - the project LICENSE and `manifest.json` (revisions, the SHA-256 of every
#   file, the implementation modules in dependency order, and the SHA-256s
#   of released standalone `extension.mjs` files a manual copy may hold).
# See Sources/CAMCore/Pets/CopilotObserverDeployment.swift. These scripts
# never place anything in a Copilot folder and never run the extension.

# Observer implementation revision. Bump it whenever an implementation file
# (extension.mjs, feed-writer.mjs, observer-core.mjs) changes: the app
# selects its bundled implementation only if its revision is at least the
# highest one selected before (never a downgrade), and the loader loads only
# the exact bytes the app recorded.
OBSERVER_PAYLOAD_REVISION=3
# Fixed-entry (loader) revision. Bump it only when loader.mjs changes: only
# then does an app replace the placed entry (normal app updates do not).
# Always greater than 1, the full-copy revision older apps placed, so they
# treat the placed entry as newer and never replace or downgrade it.
OBSERVER_ENTRY_REVISION=3
OBSERVER_SOURCE_FILES=(extension.mjs observer-core.mjs feed-writer.mjs)
# Implementation modules in dependency order; the last one exports
# `runObserver` (the loader links and imports them in this order).
OBSERVER_MODULES=(observer-core.mjs feed-writer.mjs extension.mjs)
OBSERVER_PAYLOAD_FILES=(LICENSE extension.mjs feed-writer.mjs loader.mjs observer-core.mjs)
# SHA-256 of standalone `extension.mjs` files released before this payload
# format (repository history); a manual copy holding one of them, or the
# current one, may be switched to the fixed entry after explicit consent.
OBSERVER_RELEASED_ENTRY_SHA256=(
    3ba6c12b6014c50a0ef2298dd172acec5a3fe59647103c28a44064cbab653ad0
    002d93c9fea0962e339eacebe67c541f04c27dc36694dbc81b8eb9e9d944b74e
)

# observer_source_dir PACKAGE_DIR: the canonical extension folder.
observer_source_dir() {
    echo "$1/../../integrations/copilot-extension/agentic-watcher-observer"
}

# observer_loader_source SOURCE_DIR: the canonical fixed entry (loader).
observer_loader_source() {
    echo "$1/../agentic-watcher-loader/extension.mjs"
}

# observer_manifest DIR: prints the manifest for the payload files in DIR.
observer_manifest() {
    local dir="$1" separator="" name sum current
    printf '{"format":"agentic-watcher-observer-payload","version":2,"revision":%d,"entryRevision":%d,"files":{' \
        "$OBSERVER_PAYLOAD_REVISION" "$OBSERVER_ENTRY_REVISION"
    for name in "${OBSERVER_PAYLOAD_FILES[@]}"; do
        sum="$(shasum -a 256 "$dir/$name" | awk '{ print $1 }')"
        [[ "$sum" =~ ^[0-9a-f]{64}$ ]] || return 1
        printf '%s"%s":"%s"' "$separator" "$name" "$sum"
        separator=","
    done
    printf '},"modules":['
    separator=""
    for name in "${OBSERVER_MODULES[@]}"; do
        printf '%s"%s"' "$separator" "$name"
        separator=","
    done
    printf '],"adoptable":['
    current="$(shasum -a 256 "$dir/extension.mjs" | awk '{ print $1 }')"
    printf '"%s"' "$current"
    for sum in "${OBSERVER_RELEASED_ENTRY_SHA256[@]}"; do
        [[ "$sum" == "$current" ]] || printf ',"%s"' "$sum"
    done
    printf ']}\n'
}

# check_observer_sources SOURCE_DIR LICENSE: required regular, non-empty files.
check_observer_sources() {
    local source="$1" license="$2" name loader
    [[ -d "$source" && ! -L "$source" ]] || { echo "Error: observer source folder not found: $source" >&2; return 1; }
    for name in "${OBSERVER_SOURCE_FILES[@]}"; do
        [[ -f "$source/$name" && ! -L "$source/$name" && -s "$source/$name" ]] ||
            { echo "Error: observer source file missing: $source/$name" >&2; return 1; }
    done
    loader="$(observer_loader_source "$source")"
    [[ -f "$loader" && ! -L "$loader" && -s "$loader" ]] ||
        { echo "Error: observer loader source missing: $loader" >&2; return 1; }
    [[ -f "$license" && ! -L "$license" && -s "$license" ]] ||
        { echo "Error: project license not found: $license" >&2; return 1; }
}

# write_observer_payload SOURCE_DIR LICENSE RESOURCES_DIR: creates
# RESOURCES_DIR/CopilotObserver with exact copies (the loader as
# loader.mjs) and the manifest.
write_observer_payload() {
    local source="$1" license="$2" payload="$3/CopilotObserver" name
    check_observer_sources "$source" "$license" || return 1
    [[ ! -e "$payload" && ! -L "$payload" ]] || { echo "Error: observer payload already exists: $payload" >&2; return 1; }
    mkdir "$payload"
    for name in "${OBSERVER_SOURCE_FILES[@]}"; do
        cp "$source/$name" "$payload/$name"
    done
    cp "$(observer_loader_source "$source")" "$payload/loader.mjs"
    cp "$license" "$payload/LICENSE"
    observer_manifest "$payload" > "$payload/manifest.json" || { echo "Error: could not hash the observer payload." >&2; return 1; }
    chmod 0755 "$payload"
    chmod 0644 "$payload"/*
}

# verify_observer_payload PAYLOAD_DIR SOURCE_DIR LICENSE: exact file set (no
# extras, links or subfolders), byte parity with the sources, the loader and
# the license, and the exact expected manifest.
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
    cmp -s "$(observer_loader_source "$source")" "$payload/loader.mjs" ||
        { echo "Error: bundled observer loader differs from its source." >&2; return 1; }
    cmp -s "$license" "$payload/LICENSE" || { echo "Error: bundled observer LICENSE differs from the project license." >&2; return 1; }
    [[ "$(cat "$payload/manifest.json")" == "$(observer_manifest "$payload")" ]] ||
        { echo "Error: bundled observer manifest is not the expected one." >&2; return 1; }
}
