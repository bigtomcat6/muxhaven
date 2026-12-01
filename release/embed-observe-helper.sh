#!/bin/bash
# Embed the Cloud-staged Rust observation helper in the desktop app.
#
# This phase is separate from the nested Host support app: the helper belongs
# only to the desktop, and its artifact path must stay outside the Host build
# key and runtime manifest. Xcode signs the enclosing app after this phase.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
fail() { printf 'Refusing %s\n' "$*" >&2; exit 1; }
test ! -L "${BASH_SOURCE[0]}" || fail 'a symlinked observation-helper embed phase'
test -n "${SRCROOT:-}" && test -n "${TARGET_BUILD_DIR:-}" \
    && test -n "${CONTENTS_FOLDER_PATH:-}" && test -n "${ARCHS:-}" \
    || fail 'a missing Xcode build setting for the observation helper'
repository=$(cd -P "${SRCROOT}/.." && pwd -P) || fail 'to resolve the repository root'
install_root=$(cd -P "$TARGET_BUILD_DIR" && pwd -P) || fail 'to resolve the Xcode build directory'
contents="$install_root/$CONTENTS_FOLDER_PATH"
case "/$CONTENTS_FOLDER_PATH/" in
    //*|*/../*|*/./*) fail "an unsafe desktop contents path: $CONTENTS_FOLDER_PATH" ;;
esac
output="$contents/Helpers/muxhaven-observe"
case "$output" in
    "$install_root"/*/Helpers/muxhaven-observe) ;;
    *) fail "unexpected observation-helper path: $output" ;;
esac
for directory in "$install_root/${CONTENTS_FOLDER_PATH%/*}" "$contents" "$contents/Helpers"; do
    test -d "$directory" && test ! -L "$directory" && test -O "$directory" \
        || fail "an unsafe observation-helper directory: $directory"
done
case "$ARCHS" in
    arm64) ;;
    *) fail "an unexpected observation-helper architecture: $ARCHS" ;;
esac

# The Cloud post-clone phase stages this exact regular artifact. Never read a
# product from BUILT_PRODUCTS_DIR or an artifact named by the caller's PATH.
artifact="$repository/build/rust-observe/cloud/muxhaven-observe"
for directory in "$repository/build" "$repository/build/rust-observe" \
                 "$repository/build/rust-observe/cloud"; do
    test -d "$directory" && test ! -L "$directory" && test -O "$directory" \
        || fail "an unsafe observation-helper input directory: $directory"
done
test -f "$artifact" && test -x "$artifact" && test ! -L "$artifact" && test -O "$artifact" \
    || fail "the Cloud-staged Rust observation helper is missing: $artifact"
test "$(stat -f %u "$artifact")" = "$EUID" || fail 'a foreign observation-helper artifact'
/usr/bin/python3 "$repository/scripts/app/check-observe-helper.py" "$artifact" \
    --minimum-os 26.0 || fail 'the Cloud-staged observation helper violates its binary contract'

if test -e "$output" || test -L "$output"; then
    test -f "$output" && test ! -L "$output" && test -O "$output" \
        || fail "an unsafe existing observation helper: $output"
fi
temporary=$(mktemp "$contents/Helpers/.muxhaven-observe.XXXXXXXX")
trap '/bin/rm -f "$temporary"' EXIT
/bin/cp -P "$artifact" "$temporary"
chmod 755 "$temporary"
/bin/mv -f "$temporary" "$output"
trap - EXIT

# An explicitly unsigned build has no signing context. A signing-enabled build
# must use the current Xcode identity and verify the standalone helper before
# the enclosing desktop app is sealed.
case "${CODE_SIGNING_ALLOWED:-}" in
    NO) ;;
    YES)
        identity=${EXPANDED_CODE_SIGN_IDENTITY:-}
        test -n "$identity" || fail 'a missing Xcode code-signing identity'
        options=()
        case "${ENABLE_HARDENED_RUNTIME:-}" in
            YES|true|TRUE) options=(--options runtime) ;;
        esac
        /usr/bin/codesign --force --sign "$identity" \
            ${options[@]+"${options[@]}"} "$output" \
            || fail 'to sign the observation helper'
        /usr/bin/codesign --verify --strict --verbose=2 "$output" \
            || fail 'to verify the signed observation helper'
        ;;
    *) fail 'an unexpected Xcode code-signing state for the observation helper' ;;
esac
printf 'Embedded %s\n' "$output"
