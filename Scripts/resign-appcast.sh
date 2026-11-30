#!/bin/sh
set -eu

# Re-sign an existing official update ZIP's appcast with a new enclosure URL.
# Downloads the ZIP from the allowlisted prefix, verifies the pinned sha256 and
# length, then signs. Requires SPARKLE_PRIVATE_KEY in the environment. Never
# echoes it, and never writes it to a file or to logs.
#
# Usage:
#   VERSION=1.3.2 \
#   UPDATE_DOWNLOAD_URL_PREFIX=https://macinputlock.com/updates/ \
#   ./Scripts/resign-appcast.sh
#
# Test-only entry points (no Sparkle key required):
#   VERSION=... UPDATE_DOWNLOAD_URL_PREFIX=... ./Scripts/resign-appcast.sh --validate-inputs
#   VERSION=... ZIP=/path/to/file.zip ./Scripts/resign-appcast.sh --verify-zip

PROD_PREFIX="https://macinputlock.com/updates/"
STAGING_PREFIX="https://mac-input-lock-website-staging.nick-apps.workers.dev/updates/"

normalize_prefix() {
    prefix=$1
    case "$prefix" in
        */) ;;
        *) prefix="$prefix/" ;;
    esac
    printf '%s' "$prefix"
}

version_is_valid() {
    # Marketing versions only: digits.digits.digits (e.g. 1.3.2).
    echo "$1" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'
}

expected_sha256_for() {
    case "$1" in
        1.3.2) printf '%s' "61cdaee5bf403138ff819213e6b42e45c69fa302ba9c4a2d15a597c4abd6b7e6" ;;
        *) printf '' ;;
    esac
}

expected_length_for() {
    case "$1" in
        1.3.2) printf '%s' "2965895" ;;
        *) printf '' ;;
    esac
}

file_sha256() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    elif command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        echo "Neither shasum nor sha256sum is available." >&2
        exit 1
    fi
}

file_length() {
    wc -c < "$1" | tr -d '[:space:]'
}

validate_inputs() {
    version=${VERSION:?Set VERSION, for example 1.3.2}
    if ! version_is_valid "$version"; then
        echo "VERSION must match ^[0-9]+\\.[0-9]+\\.[0-9]+$ (got: $version)" >&2
        exit 1
    fi

    expected_sha=$(expected_sha256_for "$version")
    expected_len=$(expected_length_for "$version")
    if [ -z "$expected_sha" ] || [ -z "$expected_len" ]; then
        echo "No pinned sha256/length for VERSION=$version" >&2
        exit 1
    fi

    # Distinguish unset (default to prod) from an explicitly empty prefix (reject).
    if [ -z "${UPDATE_DOWNLOAD_URL_PREFIX+x}" ]; then
        raw_prefix=$PROD_PREFIX
    else
        raw_prefix=$UPDATE_DOWNLOAD_URL_PREFIX
    fi
    if [ -z "$raw_prefix" ]; then
        echo "UPDATE_DOWNLOAD_URL_PREFIX must not be empty." >&2
        exit 1
    fi
    prefix=$(normalize_prefix "$raw_prefix")
    # Exact prefix match only. No substring, no grep, no lookalikes.
    if [ "$prefix" != "$PROD_PREFIX" ] && [ "$prefix" != "$STAGING_PREFIX" ]; then
        echo "UPDATE_DOWNLOAD_URL_PREFIX must be exactly:" >&2
        echo "  $PROD_PREFIX" >&2
        echo "or the nick-apps staging origin:" >&2
        echo "  $STAGING_PREFIX" >&2
        exit 1
    fi
}

verify_zip_file() {
    version=${VERSION:?Set VERSION, for example 1.3.2}
    zip_path=${ZIP:?Set ZIP to the file to verify}
    test -f "$zip_path" || { echo "Missing ZIP: $zip_path" >&2; exit 1; }

    expected_sha=$(expected_sha256_for "$version")
    expected_len=$(expected_length_for "$version")
    if [ -z "$expected_sha" ] || [ -z "$expected_len" ]; then
        echo "No pinned sha256/length for VERSION=$version" >&2
        exit 1
    fi

    actual_len=$(file_length "$zip_path")
    actual_sha=$(file_sha256 "$zip_path")
    if [ "$actual_len" != "$expected_len" ] || [ "$actual_sha" != "$expected_sha" ]; then
        echo "ZIP does not match the pinned official $version build." >&2
        echo "  expected length $expected_len sha256 $expected_sha" >&2
        echo "  actual   length $actual_len sha256 $actual_sha" >&2
        exit 1
    fi
}


verify_appcast_enclosure() {
    appcast_path=$1
    prefix=$2
    archive_name=$3
    test -f "$appcast_path" || { echo "Missing appcast: $appcast_path" >&2; exit 1; }
    enclosure_url=$(sed -n 's/.*<enclosure url="\([^"]*\)".*/\1/p' "$appcast_path")
    expected="${prefix}${archive_name}"
    # Exact enclosure URL only. The allowlist already ran on the prefix; this
    # asserts the signed file did not pick another host or path.
    if [ "$enclosure_url" != "$expected" ]; then
        echo "Enclosure URL must be exactly $expected" >&2
        echo "  got: ${enclosure_url:-<missing>}" >&2
        exit 1
    fi
    grep -q "sparkle:edSignature=" "$appcast_path"
    grep -q "sparkle-signatures:" "$appcast_path"
    if ! grep -q "length=\"2965895\"" "$appcast_path" && [ "$archive_name" = "Mac-Input-Lock-1.3.2.zip" ]; then
        echo "Appcast length for $archive_name must be 2965895." >&2
        exit 1
    fi
}

if [ "${1:-}" = "--validate-inputs" ]; then
    validate_inputs
    exit 0
fi

if [ "${1:-}" = "--verify-zip" ]; then
    # Still require a valid VERSION so the pin table is used.
    version=${VERSION:?Set VERSION, for example 1.3.2}
    if ! version_is_valid "$version"; then
        echo "VERSION must match ^[0-9]+\\.[0-9]+\\.[0-9]+$ (got: $version)" >&2
        exit 1
    fi
    verify_zip_file
    exit 0
fi

if [ "${1:-}" = "--check-appcast" ]; then
    validate_inputs
    version=$VERSION
    prefix=$(normalize_prefix "${UPDATE_DOWNLOAD_URL_PREFIX:-$PROD_PREFIX}")
    archive_name="Mac-Input-Lock-$version.zip"
    appcast_path=${APPCAST:?Set APPCAST to the appcast.xml to check}
    verify_appcast_enclosure "$appcast_path" "$prefix" "$archive_name"
    exit 0
fi

validate_inputs
version=$VERSION
prefix=$(normalize_prefix "${UPDATE_DOWNLOAD_URL_PREFIX:-$PROD_PREFIX}")
archive_name="Mac-Input-Lock-$version.zip"
zip_url="${prefix}${archive_name}"

: "${SPARKLE_PRIVATE_KEY:?SPARKLE_PRIVATE_KEY must be set (CI secret).}"

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
sparkle_bin="$project_dir/.build/artifacts/sparkle/Sparkle/bin"
generate_appcast="$sparkle_bin/generate_appcast"
sign_update="$sparkle_bin/sign_update"
test -x "$generate_appcast" || { echo "Run swift package resolve first." >&2; exit 1; }
test -x "$sign_update" || { echo "Sparkle signing tools are unavailable." >&2; exit 1; }

update_dir=$(mktemp -d)
trap 'rm -rf "$update_dir"' EXIT INT TERM

# Download the official ZIP from the allowlisted prefix only. Fail hard on
# any HTTP error or TLS issue; never fall back to GitHub Releases.
if ! curl -fsSL --proto =https --tlsv1.2 -o "$update_dir/$archive_name" "$zip_url"; then
    echo "Failed to download $zip_url" >&2
    exit 1
fi

ZIP="$update_dir/$archive_name" verify_zip_file

(
    cd "$update_dir"
    printf '%s' "$SPARKLE_PRIVATE_KEY" | "$generate_appcast" --ed-key-file - \
        --download-url-prefix "$prefix" \
        --link "https://macinputlock.com/" \
        --maximum-deltas 0 \
        --maximum-versions 1 \
        -o appcast.xml \
        .
)

verify_appcast_enclosure "$update_dir/appcast.xml" "$prefix" "$archive_name"

archive_signature=$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' "$update_dir/appcast.xml")
test -n "$archive_signature"
printf '%s' "$SPARKLE_PRIVATE_KEY" | "$sign_update" --ed-key-file - --verify "$update_dir/$archive_name" "$archive_signature"
printf '%s' "$SPARKLE_PRIVATE_KEY" | "$sign_update" --ed-key-file - --verify "$update_dir/appcast.xml"

mkdir -p "$project_dir/dist"
cp "$update_dir/appcast.xml" "$project_dir/dist/appcast.xml"
echo "$project_dir/dist/appcast.xml"
