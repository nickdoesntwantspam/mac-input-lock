#!/bin/sh
set -eu

# Re-sign an existing update ZIP's appcast with a new enclosure URL prefix.
# Requires SPARKLE_PRIVATE_KEY in the environment. Never echoes it, and never
# writes it to a file or to logs.
# Usage:
#   VERSION=1.3.2 \
#   UPDATE_DOWNLOAD_URL_PREFIX=https://macinputlock.com/updates/ \
#   ZIP=/path/to/Mac-Input-Lock-1.3.2.zip \
#   ./Scripts/resign-appcast.sh

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
version=${VERSION:?Set VERSION, for example 1.3.2}
zip_path=${ZIP:?Set ZIP to the existing Mac-Input-Lock-<version>.zip}
download_url_prefix=${UPDATE_DOWNLOAD_URL_PREFIX:-https://macinputlock.com/updates/}
case "$download_url_prefix" in
    */) ;;
    *) download_url_prefix="$download_url_prefix/" ;;
esac

: "${SPARKLE_PRIVATE_KEY:?SPARKLE_PRIVATE_KEY must be set (CI secret).}"

archive_name="Mac-Input-Lock-$version.zip"
test -f "$zip_path" || { echo "Missing ZIP: $zip_path" >&2; exit 1; }

sparkle_bin="$project_dir/.build/artifacts/sparkle/Sparkle/bin"
generate_appcast="$sparkle_bin/generate_appcast"
sign_update="$sparkle_bin/sign_update"
test -x "$generate_appcast" || { echo "Run swift package resolve first." >&2; exit 1; }
test -x "$sign_update" || { echo "Sparkle signing tools are unavailable." >&2; exit 1; }

update_dir=$(mktemp -d)
trap 'rm -rf "$update_dir"' EXIT INT TERM
cp "$zip_path" "$update_dir/$archive_name"

(
    cd "$update_dir"
    printf '%s' "$SPARKLE_PRIVATE_KEY" | "$generate_appcast" --ed-key-file - \
        --download-url-prefix "$download_url_prefix" \
        --link "https://macinputlock.com/" \
        --maximum-deltas 0 \
        --maximum-versions 1 \
        -o appcast.xml \
        .
)

grep -q "sparkle:edSignature=" "$update_dir/appcast.xml"
grep -q "sparkle-signatures:" "$update_dir/appcast.xml"
grep -q "${download_url_prefix}${archive_name}" "$update_dir/appcast.xml"
if grep -q "github.com/nickdoesntwantspam/mac-input-lock/releases/download/" "$update_dir/appcast.xml"; then
    echo "Refusing to emit an appcast that still points at a GitHub ZIP." >&2
    exit 1
fi

archive_signature=$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' "$update_dir/appcast.xml")
test -n "$archive_signature"
printf '%s' "$SPARKLE_PRIVATE_KEY" | "$sign_update" --ed-key-file - --verify "$update_dir/$archive_name" "$archive_signature"
printf '%s' "$SPARKLE_PRIVATE_KEY" | "$sign_update" --ed-key-file - --verify "$update_dir/appcast.xml"

mkdir -p "$project_dir/dist"
cp "$update_dir/appcast.xml" "$project_dir/dist/appcast.xml"
echo "$project_dir/dist/appcast.xml"
