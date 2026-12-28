#!/usr/bin/env bash
# Vendor ShortcutRecorder as pure source. No helpers, no prebuilt binaries.
# Usage: ./vendor/scripts/update_shortcut_recorder.sh --update
set -euo pipefail
. "$(dirname "$0")/lib/common.sh"

UPSTREAM_COMMIT="52c6273d233f7794e4fd5d22f50d2de0e4e41b19"
UPSTREAM_BRANCH="alt-tab-current"
GIT_URL="https://github.com/lwouis/ShortcutRecorder.git"
DEST="vendor/ShortcutRecorder"

require_update_flag "${1:-}" "$0" "refreshes $DEST to ${UPSTREAM_COMMIT:0:8}"
mktempdir

UPSTREAM_SHA="$(git_clone_commit "$GIT_URL" "$UPSTREAM_COMMIT" "$TMP/src")"

# Merge upstream changes into the retained files. Replacing the whole directory
# would restore unused monitors, validators and themes and lose local keyboard fixes.
previous="$(sed -n 's/^VERSION=.*@//p' "$DEST/UPSTREAM")"
[[ "$previous" =~ ^[0-9a-f]{40}$ ]] || { echo "Missing previous ShortcutRecorder revision" >&2; exit 1; }
sources="$DEST/Sources/ShortcutRecorder"
mkdir -p "$TMP/merged"
for file in "$sources"/*.m "$sources"/include/ShortcutRecorder/*.h; do
    name="${file##*/}"
    git -C "$TMP/src" show "$previous:Library/$name" > "$TMP/base"
    git merge-file -p "$file" "$TMP/base" "$TMP/src/Library/$name" > "$TMP/merged/$name" || {
        echo "Resolve ShortcutRecorder changes in $name before updating" >&2
        exit 1
    }
done

# Translations and artwork are curated here. Review upstream additions separately.
git -C "$TMP/src" diff --stat "$previous" HEAD -- Resources
git -C "$TMP/src" diff --name-status --diff-filter=ADR "$previous" HEAD -- Library
for file in "$sources"/*.m "$sources"/include/ShortcutRecorder/*.h; do
    cmp -s "$TMP/merged/${file##*/}" "$file" || cp "$TMP/merged/${file##*/}" "$file"
done
if [[ "$previous" != "$UPSTREAM_SHA" ]]; then
    write_upstream "$DEST" "$UPSTREAM_BRANCH@$UPSTREAM_SHA" "$GIT_URL"
fi
done_msg "$DEST" "${UPSTREAM_SHA:0:8}"
