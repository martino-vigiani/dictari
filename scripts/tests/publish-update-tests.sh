#!/bin/bash
# shellcheck disable=SC2016,SC2034

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PUBLISH_SCRIPT="$(cd -- "$SCRIPT_DIR/.." && pwd -P)/publish-update.sh"
# shellcheck source=scripts/publish-update.sh
source "$PUBLISH_SCRIPT"

TEST_ROOT="$(mktemp -d /tmp/dictari-publisher-tests.XXXXXX)"
trap 'rm -rf -- "$TEST_ROOT"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_equal() {
  [[ "$1" == "$2" ]] || fail "expected '$2', got '$1'"
}

assert_failure() {
  if "$@" > "$TEST_ROOT/expected-failure.log" 2>&1; then
    fail "expected failure: $*"
  fi
}

marker_line() {
  grep -nF "$1" "$PUBLISH_SCRIPT" | tail -1 | cut -d: -f1
}

FAKE_GH="$TEST_ROOT/gh"
cat > "$FAKE_GH" <<'FAKE_GH_SCRIPT'
#!/bin/bash
set -euo pipefail

case "${FAKE_GH_MODE:?}" in
  transport)
    echo 'gh: upstream unavailable (HTTP 503)' >&2
    exit 1
    ;;
  missing)
    echo '{"message":"Not Found","status":"404"}'
    echo 'gh: Not Found (HTTP 404)' >&2
    exit 1
    ;;
  feed)
    content="$(/usr/bin/base64 < "${FAKE_FEED_FILE:?}" | tr -d '\n')"
    jq -n --arg sha 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' \
      --arg content "$content" '{sha: $sha, encoding: "base64", content: $content}'
    ;;
  cas-ok)
    printf '%s\n' "$*" >> "${FAKE_GH_LOG:?}"
    ;;
  legacy)
    printf '%s\n' "$*" >> "${FAKE_GH_LOG:?}"
    case "$*" in
      *'--method PUT'*)
        for argument in "$@"; do
          [[ "$argument" == content=* ]] || continue
          stored="$(printf '%s' "${argument#content=}" | /usr/bin/base64 -D | git hash-object --stdin)"
        done
        echo "${FAKE_STORED_SHA:-$stored}"
        ;;
      *contents/appcast.xml*)
        content="$(/usr/bin/base64 < "${FAKE_FEED_FILE:?}" | tr -d '\n')"
        jq -n --arg sha 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' \
          --arg content "$content" '{sha: $sha, encoding: "base64", content: $content}'
        ;;
      *) jq -n --argjson archived "${FAKE_ARCHIVED:?}" '{archived: $archived}' ;;
    esac
    ;;
  cas-fail)
    printf '%s\n' "$*" >> "${FAKE_GH_LOG:?}"
    exit 1
    ;;
  *)
    echo "unexpected fake gh mode: $FAKE_GH_MODE" >&2
    exit 2
    ;;
esac
FAKE_GH_SCRIPT
chmod +x "$FAKE_GH"

VALID_FEED="$TEST_ROOT/appcast.xml"
cat > "$VALID_FEED" <<'XML'
<?xml version="1.0"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <item>
      <sparkle:version>7</sparkle:version>
      <sparkle:shortVersionString>0.2.0</sparkle:shortVersionString>
      <enclosure url="https://example.invalid/Dictari-0.2.0.dmg"/>
    </item>
  </channel>
</rss>
XML

MALFORMED_FEED="$TEST_ROOT/malformed.xml"
cat > "$MALFORMED_FEED" <<'XML'
<rss><channel><item></rss>
XML

# Semantic version ordering is portable and fail-closed for visible downgrades/equality.
is_semver 0.2.0 || fail 'valid SemVer was rejected'
is_semver 0.2.0-beta.2 || fail 'valid prerelease was rejected'
assert_failure is_semver 01.2.0
assert_failure is_semver 0.2.0.1
assert_equal "$(semver_compare 0.1.9 0.2.0)" '-1'
assert_equal "$(semver_compare 0.2.0 0.2.0)" '0'
assert_equal "$(semver_compare 0.2.0 0.2.0-rc.1)" '1'
assert_equal "$(semver_compare 0.2.0-beta.2 0.2.0-beta.10)" '-1'

# XML must parse and contain valid build/marketing versions before publication proceeds.
XMLLINT_BIN="$(command -v xmllint)"
read_feed_bounds "$VALID_FEED"
assert_equal "$PARSED_MAX_BUILD" '7'
assert_equal "$PARSED_MAX_VERSION" '0.2.0'
assert_failure read_feed_bounds "$MALFORMED_FEED"

# Only a confirmed 404 is bootstrap; transport/5xx and malformed 200 responses abort.
GH_BIN="$FAKE_GH"
FEED_ENDPOINT='repos/example/dictari/contents/appcast.xml'
TMP_ROOT="$TEST_ROOT/snapshot"
mkdir -p "$TMP_ROOT"
PUBLISHED_FEED_FILE="$TMP_ROOT/live.xml"
export FAKE_GH_MODE=transport
assert_failure snapshot_feed
export FAKE_GH_MODE=missing
snapshot_feed
assert_equal "$PUBLISHED_FEED_EXISTS" '0'
export FAKE_GH_MODE=feed FAKE_FEED_FILE="$MALFORMED_FEED"
assert_failure snapshot_feed
export FAKE_FEED_FILE="$VALID_FEED"
snapshot_feed
assert_equal "$PUBLISHED_FEED_EXISTS" '1'
assert_equal "$PUBLISHED_FEED_SHA" 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
assert_equal "$PARSED_MAX_BUILD" '7'

# The PUT uses the SHA captured with the feed bytes and never retries a failed CAS blindly.
APPCAST="$VALID_FEED"
VERSION='0.3.0'
BUILD_NUMBER='8'
FAKE_GH_LOG="$TEST_ROOT/gh.log"
export FAKE_GH_LOG
export FAKE_GH_MODE=cas-ok
publish_feed_cas
grep -Fq 'sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' "$FAKE_GH_LOG" \
  || fail 'CAS PUT did not use the captured feed SHA'
assert_equal "$(wc -l < "$FAKE_GH_LOG" | tr -d ' ')" '1'

export FAKE_GH_MODE=cas-fail
assert_failure publish_feed_cas
assert_equal "$(wc -l < "$FAKE_GH_LOG" | tr -d ' ')" '2'

# Old installs: the feed of the previous repository gets the same bytes, only from the production
# channel, only while that repository is writable, and only when the bytes differ.
OLD_FEED="$TEST_ROOT/old-appcast.xml"
MOVED_FEED="$TEST_ROOT/moved-appcast.xml"
NEWER_FEED="$TEST_ROOT/newer-appcast.xml"
DOWNLOAD_PREFIX='https://github.com/example/dictari/releases/download/updates'
sed 's/0\.2\.0/0.1.0/g' "$VALID_FEED" > "$OLD_FEED"
sed "s#https://example.invalid#$DOWNLOAD_PREFIX#" "$OLD_FEED" > "$MOVED_FEED"
sed 's#version>7<#version>9<#' "$VALID_FEED" > "$NEWER_FEED"
mirror_puts() { grep -c -- '--method PUT' "$FAKE_GH_LOG" || true; }
PRODUCTION_UPDATE_REPO='example/dictari' UPDATE_REPO='example/dictari'
LEGACY_UPDATE_REPO='example/old-updates'
export FAKE_GH_MODE=legacy FAKE_ARCHIVED=false FAKE_FEED_FILE="$OLD_FEED"
: > "$FAKE_GH_LOG"
mirror_feed_to_legacy_repo
assert_equal "$(mirror_puts)" '1'
grep -Fq 'repos/example/old-updates/contents/appcast.xml' "$FAKE_GH_LOG" \
  || fail 'the mirror did not write to the old repository'
grep -Fq 'sha=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' "$FAKE_GH_LOG" \
  || fail 'the mirror PUT did not use the old feed SHA'
# GitHub must confirm the exact bytes.
export FAKE_STORED_SHA='cccccccccccccccccccccccccccccccccccccccc'
assert_failure mirror_feed_to_legacy_repo
unset FAKE_STORED_SHA
: > "$FAKE_GH_LOG"
FAKE_FEED_FILE="$VALID_FEED" mirror_feed_to_legacy_repo
FAKE_FEED_FILE="$MOVED_FEED" FAKE_ARCHIVED=true mirror_feed_to_legacy_repo
FAKE_GH_MODE=missing mirror_feed_to_legacy_repo
UPDATE_REPO='example/test-channel' mirror_feed_to_legacy_repo
LEGACY_UPDATE_REPO='' mirror_feed_to_legacy_repo
# Archived before its feed ever moved: publishing would leave those installs behind for good.
export FAKE_ARCHIVED=true
assert_failure mirror_feed_to_legacy_repo
# A run that lost a race never puts an older build back, and a broken old feed is not replaced.
export FAKE_ARCHIVED=false FAKE_FEED_FILE="$NEWER_FEED"
assert_failure mirror_feed_to_legacy_repo
export FAKE_FEED_FILE="$MALFORMED_FEED"
assert_failure mirror_feed_to_legacy_repo
export FAKE_GH_MODE=transport
assert_failure mirror_feed_to_legacy_repo
assert_equal "$(mirror_puts)" '0'

# Only Dictari's own channel writes to its old feed, and no development build reaches either one.
assert_equal "$(legacy_repo_for martino-vigiani/dictari)" 'martino-vigiani/dictari-updates'
assert_equal "$(legacy_repo_for example/dictari)" ''
is_live_channel example/dictari || fail 'the production channel accepts development builds'
is_live_channel martino-vigiani/dictari-updates || fail 'the old channel accepts development builds'
assert_failure is_live_channel example/test-channel
grep -Fq 'if is_live_channel "$UPDATE_REPO"; then' "$PUBLISH_SCRIPT" \
  || fail 'the development build check no longer covers every live channel'
grep -Fq '${DICTARI_LEGACY_UPDATE_REPO-$(legacy_repo_for "$PRODUCTION_UPDATE_REPO")}' "$PUBLISH_SCRIPT" \
  || fail 'the old feed no longer depends on the production channel'

# The feed kept in this repository and the address compiled into the app belong together.
PROJECT_DIR="$(cd -- "$SCRIPT_DIR/../.." && pwd -P)"
read_feed_bounds "$PROJECT_DIR/appcast.xml"
grep -Fq 'raw.githubusercontent.com/martino-vigiani/dictari/main/appcast.xml' \
  "$PROJECT_DIR/Sources/Dictari/App/Info.plist" || fail 'the app does not read the feed of this repository'
foreign_archives="$(grep -F 'enclosure url=' "$PROJECT_DIR/appcast.xml" \
  | grep -vF 'https://github.com/martino-vigiani/dictari/releases/download/updates/' || true)"
[[ -z "$foreign_archives" ]] || fail 'the feed points to archives outside this repository'

# Keep the mutation order mechanically locked: validate collisions, upload, probe all, feed CAS.
collision_line="$(marker_line '# Pass 1 is read-only')"
upload_line="$(marker_line '# Pass 2 mutates')"
probe_line="$(marker_line '# Refresh and prove every referenced DMG/delta')"
mirror_line="$(marker_line '  mirror_feed_to_legacy_repo')"
feed_line="$(marker_line '# Publish last with the SHA captured before any work')"
(( collision_line < upload_line \
  && upload_line < probe_line \
  && probe_line < mirror_line \
  && mirror_line < feed_line )) \
  || fail 'unsafe publication ordering in main()'

# Resuming an interrupted publication finds every asset already uploaded. The upload loop must then
# do nothing; under `set -u`, bash 3.2 aborts on a plain expansion of an empty array.
upload_loop="$(sed -n '/# Pass 2 mutates/,/^  done$/p' "$PUBLISH_SCRIPT")"
[[ -n "$upload_loop" ]] || fail 'the upload loop was not found'
resume_uploads() {
  local -a missing_artifacts
  missing_artifacts=("$@")
  eval "$upload_loop"
}
UPDATE_TAG='updates' UPDATE_REPO='example/dictari'
fake_upload() { echo "$*" >> "$TEST_ROOT/uploads.log"; }
GH_BIN=fake_upload
: > "$TEST_ROOT/uploads.log"
(resume_uploads) || fail 'a resumed publication with nothing left to upload aborts'
assert_equal "$(wc -l < "$TEST_ROOT/uploads.log" | tr -d ' ')" '0'
(resume_uploads "$TEST_ROOT/one file.dmg" "$TEST_ROOT/two.delta")
assert_equal "$(wc -l < "$TEST_ROOT/uploads.log" | tr -d ' ')" '2'

if grep -q -- '--clobber\|EXISTING_SHA' "$PUBLISH_SCRIPT"; then
  fail 'publisher contains a mutable upload or a fresh pre-PUT SHA lookup'
fi
grep -q 'for artifact in "${ARTIFACTS\[@\]}"' "$PUBLISH_SCRIPT" \
  || fail 'publisher no longer verifies the complete artifact set'
grep -q 'Apple Development updates are forbidden on the production channel' "$PUBLISH_SCRIPT" \
  || fail 'development builds can reach the production channel'
grep -q 'xcrun stapler validate "$dmg"' "$PUBLISH_SCRIPT" \
  || fail 'reused Developer ID archives are not checked for notarization'
grep -q 'spctl -a -t exec -vv "$app_path"' "$PUBLISH_SCRIPT" \
  || fail 'reused Developer ID apps are not checked by Gatekeeper'

echo 'PASS: Dictari publisher safety checks'
