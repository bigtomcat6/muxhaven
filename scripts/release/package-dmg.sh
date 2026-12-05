#!/bin/bash
# This script consumes a hosted unsigned archive; it never compiles local code.
set +x
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
script_dir=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
helper="$script_dir/artifact.py"
archive_root=${1:-}
output_dir=${2:-}
fail() { printf 'Release refused: %s\n' "$*" >&2; exit 1; }
test -n "$archive_root" && test -n "$output_dir" || fail 'an unsigned xcarchive and output directory are required'
case "$archive_root" in /*) ;; *) fail "relative archive path: $archive_root" ;; esac
case "$output_dir" in /*) ;; *) fail "relative output directory: $output_dir" ;; esac
test -d "$archive_root" && test ! -L "$archive_root" || fail 'the hosted unsigned archive is missing'
version=$(python3 "$helper" validate-env)
python3 "$helper" validate-toolchain
test "$(uname -m)" = arm64 || fail 'an arm64 hosted macOS runner is required'
archive_app="$archive_root/Products/Applications/MuxHaven.app"
test -d "$archive_app" && test ! -L "$archive_app" || fail 'archive does not contain MuxHaven.app'
# Validate everything possible before unlocking any signing material.
python3 "$helper" inspect-app "$archive_app"
for secret in DEVELOPER_ID_P12_BASE64 DEVELOPER_ID_P12_PASSWORD ASC_KEY_ID ASC_ISSUER_ID ASC_PRIVATE_KEY; do
    test -n "${!secret:-}" || fail "missing hosted environment secret: $secret"
done
if test -e "$output_dir" || test -L "$output_dir"; then
    test -d "$output_dir" && test ! -L "$output_dir" && test -O "$output_dir" || fail 'unsafe release output directory'
    test -z "$(find "$output_dir" -mindepth 1 -maxdepth 1 -print -quit)" || fail 'release output directory must be empty'
else
    mkdir -m 700 "$output_dir"
fi

stage=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/muxhaven-release.XXXXXXXX")
keychain="$stage/release.keychain-db"
keychain_created=false
search_list_changed=false
mounted=false
original_keychains=()
cleanup() {
    local status=$?
    trap - EXIT
    if "$search_list_changed"; then security list-keychains -d user -s ${original_keychains[@]+"${original_keychains[@]}"} >/dev/null 2>&1 || status=1; fi
    if "$keychain_created"; then security delete-keychain "$keychain" >/dev/null 2>&1 || status=1; fi
    rm -rf "$stage/private"
    if "$mounted"; then
        if hdiutil detach "$stage/mount" >/dev/null 2>&1; then mounted=false; else status=1; fi
    fi
    if ! "$mounted"; then rm -rf "$stage"; fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -m 700 "$stage/private" "$stage/disk"
python3 "$helper" prepare-secrets "$stage/private"
unset DEVELOPER_ID_P12_BASE64 ASC_PRIVATE_KEY
keychain_password=$(openssl rand -hex 32)
security list-keychains -d user > "$stage/private/search-list"
while IFS= read -r existing; do original_keychains+=("$existing"); done < <(python3 - "$stage/private/search-list" <<'PY'
import shlex
import sys
from pathlib import Path
for path in shlex.split(Path(sys.argv[1]).read_text()):
    print(path)
PY
)
security create-keychain -p "$keychain_password" "$keychain"
keychain_created=true
security set-keychain-settings -lut 21600 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
security import "$stage/private/signing.p12" -k "$keychain" -P "$DEVELOPER_ID_P12_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security >/dev/null
unset DEVELOPER_ID_P12_PASSWORD
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain" >/dev/null
unset keychain_password
security list-keychains -d user -s "$keychain" ${original_keychains[@]+"${original_keychains[@]}"}
search_list_changed=true
security find-identity -v -p codesigning "$keychain" > "$stage/private/identities"
identity=$(python3 - "$stage/private/identities" <<'PY'
from pathlib import Path
import re
import sys
text = Path(sys.argv[1]).read_text()
matches = re.findall(r'\b([0-9A-F]{40}) "Developer ID Application: Hao Zhang \(XD63JV858G\)"', text)
if len(matches) != 1:
    print("Release refused: exactly one valid personal Developer ID Application identity is required", file=sys.stderr)
    sys.exit(1)
print(matches[0])
PY
)
rm -f "$stage/private/signing.p12" "$stage/private/identities"

app="$stage/disk/MuxHaven.app"
ditto "$archive_app" "$app"
plist="$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $MUXHAVEN_BUILD_NUMBER" "$plist"
/usr/libexec/PlistBuddy -c 'Set :LSMinimumSystemVersion 26.0' "$plist"
plutil -lint "$plist"
sign_code() {
    codesign --force --sign "$identity" --keychain "$keychain" --options runtime --timestamp "$1"
    codesign --verify --strict --verbose=2 "$1"
    codesign --display --verbose=4 "$1" 2> "$stage/private/signature"
    grep -q '^TeamIdentifier=XD63JV858G$' "$stage/private/signature" || fail 'signed code has the wrong team'
    grep -q '^Authority=Developer ID Application: Hao Zhang (XD63JV858G)$' "$stage/private/signature" || fail 'signed code has the wrong developer identity'
    grep -Eq '^CodeDirectory .*flags=.*runtime' "$stage/private/signature" || fail 'hardened runtime is missing'
    grep -q '^Timestamp=' "$stage/private/signature" || fail 'secure signing timestamp is missing'
}
sign_code "$app/Contents/Helpers/muxhaven-hook"
sign_code "$app/Contents/Helpers/muxhaven-agent"
sign_code "$app/Contents/Helpers/muxhaven-observe"
sign_code "$app/Contents/MacOS/muxhaven-host"
support="$app/Contents/Helpers/MuxHavenHostRuntime.app"
test -d "$support" && test ! -L "$support" || fail 'archive is missing its independent Host support app'
sign_code "$support/Contents/Helpers/muxhaven-hook"
sign_code "$support/Contents/Helpers/muxhaven-agent"
sign_code "$support/Contents/MacOS/muxhaven-host"
sign_code "$support"
# Verify the support app as a standalone signed artifact: after the desktop
# signature and after relocation to the DMG, it must still verify on its own.
codesign --verify --deep --strict --verbose=2 "$support"
sign_code "$app"
codesign --verify --deep --strict --verbose=2 "$app"
codesign --verify --deep --strict --verbose=2 "$support"
python3 "$helper" inspect-app "$app" --distribution

notarize() {
    local file="$1" label="$2" result="$stage/private/notary-$2.json" submission
    # A timeout, network failure, or non-Accepted status always stops packaging.
    # Never dump the raw notary response or authentication command into logs.
    if ! xcrun notarytool submit "$file" --key "$stage/private/AuthKey.p8" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" --wait --timeout 45m --output-format json > "$result" 2> "$stage/private/notary-error"; then
        printf 'Release refused: %s notarization failed or timed out; no release was published\n' "$label" >&2
        return 1
    fi
    # Command substitutions do not reliably inherit Bash errexit; explicitly
    # propagate parser failure instead of printing a false Accepted result.
    submission=$(python3 "$helper" notary-result "$result") || return 1
    printf '%s notarization Accepted: %s\n' "$label" "$submission" >&2
    printf '%s' "$submission"
}
ditto -c -k --keepParent "$app" "$stage/MuxHaven.zip"
app_id=$(notarize "$stage/MuxHaven.zip" app)
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --deep --strict --verbose=2 "$app"
spctl --assess --type execute --verbose=2 "$app"
ln -s /Applications "$stage/disk/Applications"
dmg="$output_dir/MuxHaven-$version-macOS-arm64.dmg"
hdiutil create -volname "MuxHaven $version" -srcfolder "$stage/disk" -format UDZO -fs HFS+ -ov "$dmg"
codesign --force --sign "$identity" --keychain "$keychain" --timestamp "$dmg"
codesign --verify --strict --verbose=2 "$dmg"
codesign --display --verbose=4 "$dmg" 2> "$stage/private/dmg-signature"
grep -q '^TeamIdentifier=XD63JV858G$' "$stage/private/dmg-signature" || fail 'DMG has the wrong signing team'
grep -q '^Authority=Developer ID Application: Hao Zhang (XD63JV858G)$' "$stage/private/dmg-signature" || fail 'DMG has the wrong developer identity'
grep -q '^Timestamp=' "$stage/private/dmg-signature" || fail 'DMG secure timestamp is missing'
dmg_id=$(notarize "$dmg" dmg)
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
codesign --verify --strict --verbose=2 "$dmg"
spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
hdiutil verify "$dmg"
mkdir -m 700 "$stage/mount"
hdiutil attach -readonly -nobrowse -mountpoint "$stage/mount" "$dmg" >/dev/null
mounted=true
test -L "$stage/mount/Applications" && test "$(readlink "$stage/mount/Applications")" = /Applications || fail 'DMG is missing its Applications shortcut'
python3 "$helper" inspect-app "$stage/mount/MuxHaven.app" --distribution
codesign --verify --deep --strict --verbose=2 "$stage/mount/MuxHaven.app"
xcrun stapler validate "$stage/mount/MuxHaven.app"
spctl --assess --type execute --verbose=2 "$stage/mount/MuxHaven.app"
hdiutil detach "$stage/mount" >/dev/null
mounted=false
python3 "$helper" write-manifest "$output_dir" "$app_id" "$dmg_id"
python3 "$helper" validate-assets "$output_dir"
printf 'Signed, notarized and stapled %s asset set in %s\n' "$MUXHAVEN_RELEASE_TAG" "$output_dir"
