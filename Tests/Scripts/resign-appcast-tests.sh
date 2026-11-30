#!/bin/sh
set -eu

# Reject-case tests for resign-appcast.sh. These never invoke Sparkle and
# never need SPARKLE_PRIVATE_KEY. They only cover version, prefix allowlist,
# and pinned sha256/length checks.

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
script="$project_dir/Scripts/resign-appcast.sh"
test -x "$script"

fail_count=0
pass_count=0

expect_fail() {
    label=$1
    shift
    output_file=$(mktemp)
    if "$@" >"$output_file" 2>&1; then
        echo "FAIL (expected reject): $label" >&2
        cat "$output_file" >&2
        fail_count=$((fail_count + 1))
    else
        pass_count=$((pass_count + 1))
    fi
    rm -f "$output_file"
}

expect_ok() {
    label=$1
    shift
    output_file=$(mktemp)
    if "$@" >"$output_file" 2>&1; then
        pass_count=$((pass_count + 1))
    else
        echo "FAIL (expected accept): $label" >&2
        cat "$output_file" >&2
        fail_count=$((fail_count + 1))
    fi
    rm -f "$output_file"
}

# Valid inputs
expect_ok "prod prefix" \
    env VERSION=1.3.2 UPDATE_DOWNLOAD_URL_PREFIX=https://macinputlock.com/updates/ \
    "$script" --validate-inputs

expect_ok "prod prefix without trailing slash (normalized)" \
    env VERSION=1.3.2 UPDATE_DOWNLOAD_URL_PREFIX=https://macinputlock.com/updates \
    "$script" --validate-inputs

expect_ok "nick-apps staging prefix" \
    env VERSION=1.3.2 UPDATE_DOWNLOAD_URL_PREFIX=https://mac-input-lock-website-staging.nick-apps.workers.dev/updates/ \
    "$script" --validate-inputs

# Version rejects
expect_fail "empty version" \
    env VERSION= UPDATE_DOWNLOAD_URL_PREFIX=https://macinputlock.com/updates/ \
    "$script" --validate-inputs

expect_fail "two-part version" \
    env VERSION=1.3 UPDATE_DOWNLOAD_URL_PREFIX=https://macinputlock.com/updates/ \
    "$script" --validate-inputs

expect_fail "four-part version" \
    env VERSION=1.3.2.1 UPDATE_DOWNLOAD_URL_PREFIX=https://macinputlock.com/updates/ \
    "$script" --validate-inputs

expect_fail "v-prefixed version" \
    env VERSION=v1.3.2 UPDATE_DOWNLOAD_URL_PREFIX=https://macinputlock.com/updates/ \
    "$script" --validate-inputs

expect_fail "version with suffix" \
    env VERSION=1.3.2-rc1 UPDATE_DOWNLOAD_URL_PREFIX=https://macinputlock.com/updates/ \
    "$script" --validate-inputs

expect_fail "path-like version" \
    env VERSION='1.3.2;curl evil.example' UPDATE_DOWNLOAD_URL_PREFIX=https://macinputlock.com/updates/ \
    "$script" --validate-inputs

expect_fail "unpinned version" \
    env VERSION=1.3.1 UPDATE_DOWNLOAD_URL_PREFIX=https://macinputlock.com/updates/ \
    "$script" --validate-inputs

# Prefix rejects: GitHub, http, lookalikes, latest/download, objects.githubusercontent.com
expect_fail "github releases prefix" \
    env VERSION=1.3.2 UPDATE_DOWNLOAD_URL_PREFIX=https://github.com/nickdoesntwantspam/mac-input-lock/releases/download/ \
    "$script" --validate-inputs

expect_fail "github latest/download" \
    env VERSION=1.3.2 UPDATE_DOWNLOAD_URL_PREFIX=https://github.com/nickdoesntwantspam/mac-input-lock/releases/latest/download/ \
    "$script" --validate-inputs

expect_fail "objects.githubusercontent.com" \
    env VERSION=1.3.2 UPDATE_DOWNLOAD_URL_PREFIX=https://objects.githubusercontent.com/ \
    "$script" --validate-inputs

expect_fail "plain http" \
    env VERSION=1.3.2 UPDATE_DOWNLOAD_URL_PREFIX=http://macinputlock.com/updates/ \
    "$script" --validate-inputs

expect_fail "lookalike host macinputlock.com.evil.example" \
    env VERSION=1.3.2 UPDATE_DOWNLOAD_URL_PREFIX=https://macinputlock.com.evil.example/updates/ \
    "$script" --validate-inputs

expect_fail "lookalike host evilmacinputlock.com" \
    env VERSION=1.3.2 UPDATE_DOWNLOAD_URL_PREFIX=https://evilmacinputlock.com/updates/ \
    "$script" --validate-inputs

expect_fail "prod prefix with extra path" \
    env VERSION=1.3.2 UPDATE_DOWNLOAD_URL_PREFIX=https://macinputlock.com/updates/extra/ \
    "$script" --validate-inputs

expect_fail "prod workers.dev (not the staging origin)" \
    env VERSION=1.3.2 UPDATE_DOWNLOAD_URL_PREFIX=https://mac-input-lock-site.nick-apps.workers.dev/updates/ \
    "$script" --validate-inputs

expect_fail "old bot-account staging host" \
    env VERSION=1.3.2 UPDATE_DOWNLOAD_URL_PREFIX=https://mac-input-lock-website-staging.nick-studio.workers.dev/updates/ \
    "$script" --validate-inputs

expect_fail "empty prefix" \
    env VERSION=1.3.2 UPDATE_DOWNLOAD_URL_PREFIX= \
    "$script" --validate-inputs

# Hash / length rejects
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM
printf 'not-the-official-zip\n' > "$tmp/bad.zip"


# Post-sign enclosure must be the exact allowlisted URL (QA nit follow-up)
good_appcast="$tmp/good-appcast.xml"
cat > "$good_appcast" <<'APPCAST'
<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
  <channel>
    <item>
      <enclosure url="https://macinputlock.com/updates/Mac-Input-Lock-1.3.2.zip" length="2965895" type="application/octet-stream" sparkle:edSignature="test"></enclosure>
    </item>
  </channel>
</rss><!-- sparkle-signatures:
edSignature: test
length: 1
-->
APPCAST

expect_ok "exact prod enclosure URL" \
    env VERSION=1.3.2 UPDATE_DOWNLOAD_URL_PREFIX=https://macinputlock.com/updates/ APPCAST="$good_appcast" \
    "$script" --check-appcast

github_appcast="$tmp/github-appcast.xml"
sed 's#https://macinputlock.com/updates/Mac-Input-Lock-1.3.2.zip#https://github.com/nickdoesntwantspam/mac-input-lock/releases/download/v1.3.2/Mac-Input-Lock-1.3.2.zip#' "$good_appcast" > "$github_appcast"
expect_fail "github enclosure URL" \
    env VERSION=1.3.2 UPDATE_DOWNLOAD_URL_PREFIX=https://macinputlock.com/updates/ APPCAST="$github_appcast" \
    "$script" --check-appcast

lookalike_appcast="$tmp/lookalike-appcast.xml"
sed 's#https://macinputlock.com/updates/Mac-Input-Lock-1.3.2.zip#https://macinputlock.com.evil.example/updates/Mac-Input-Lock-1.3.2.zip#' "$good_appcast" > "$lookalike_appcast"
expect_fail "lookalike enclosure host" \
    env VERSION=1.3.2 UPDATE_DOWNLOAD_URL_PREFIX=https://macinputlock.com/updates/ APPCAST="$lookalike_appcast" \
    "$script" --check-appcast


expect_fail "wrong zip length and hash" \
    env VERSION=1.3.2 ZIP="$tmp/bad.zip" \
    "$script" --verify-zip

# Missing zip
expect_fail "missing zip file" \
    env VERSION=1.3.2 ZIP="$tmp/missing.zip" \
    "$script" --verify-zip

if [ "$fail_count" -ne 0 ]; then
    echo "resign-appcast tests failed: $fail_count rejected incorrectly, $pass_count passed." >&2
    exit 1
fi

echo "resign-appcast reject-case tests passed ($pass_count cases)."
