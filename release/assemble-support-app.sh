#!/bin/bash
# Build-phase owner for the nested, independent Host support app.
#
# Xcode compiles the Host and Hook targets and embeds them in the desktop app.
# This phase then uses Task 2's manifest generator and Task 3's assembler with
# the native build's own effective settings. The nested app carries its own
# host-build.json, launch agent and resources; it never inherits the desktop's
# release-source.json or runtime-build.json. At the end of this phase the
# desktop's pinned Rust observation helper is embedded and signed by the
# separate embed-observe-helper.sh path; it never enters this support runtime or
# its Host build key.
# Archive tool products may be symlinks;
# use the regular copies Xcode has already embedded at TARGET_BUILD_DIR instead.
# When Xcode signs the outer desktop after this phase, the nested support app must
# already be sealed inside-out; the later Developer ID re-sign remains separate.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
fail() { printf 'Refusing %s\n' "$*" >&2; exit 1; }
test ! -L "${BASH_SOURCE[0]}" || fail 'a symlinked support-app build phase'
test -n "${SRCROOT:-}" && test -n "${TARGET_BUILD_DIR:-}" \
    && test -n "${CONTENTS_FOLDER_PATH:-}" && test -n "${TARGET_TEMP_DIR:-}" \
    && test -n "${CONFIGURATION:-}" && test -n "${MACOSX_DEPLOYMENT_TARGET:-}" \
    && test -n "${SWIFT_VERSION:-}" \
    || fail 'a missing Xcode build setting for the Host support app'
repository=$(cd -P "${SRCROOT}/.." && pwd -P)
install_root=$(cd -P "$TARGET_BUILD_DIR" && pwd -P)
contents="$install_root/$CONTENTS_FOLDER_PATH"
case "/$CONTENTS_FOLDER_PATH/" in
    //*|*/../*|*/./*) fail "an unsafe desktop contents path: $CONTENTS_FOLDER_PATH" ;;
esac
output="$contents/Helpers/MuxHavenHostRuntime.app"
case "$output" in
    "$install_root"/*/Helpers/MuxHavenHostRuntime.app) ;;
    *) fail "unexpected Host support app path: $output" ;;
esac
parent=$(dirname "$output")
for directory in "$install_root/${CONTENTS_FOLDER_PATH%/*}" "$contents" \
                 "$contents/MacOS" "$parent" "$TARGET_TEMP_DIR"; do
    test -d "$directory" && test ! -L "$directory" && test -O "$directory" \
        || fail "an unsafe Host support app input directory: $directory"
done
for executable in "$contents/MacOS/muxhaven-host" "$contents/Helpers/muxhaven-hook" \
                  "$contents/Helpers/muxhaven-agent"; do
    test -f "$executable" && test -x "$executable" && test ! -L "$executable" \
        && test -O "$executable" || fail "an unsafe embedded executable: $executable"
done
architecture=${ARCHS:-}
case "$architecture" in
    arm64) ;;
    *) fail "an unexpected Host architecture: $architecture" ;;
esac
# The prompt is a SwiftPM resource for the ingress target. Xcode normally embeds
# the package resource bundle beside the desktop resources; if this phase runs
# before that copy, stage it here so the independently published runtime carries
# the same prompt as the app. The shared stager validates the complete source
# tree before copying, and removes stale signatures only from its destination.
ingress_bundle="$contents/Resources/MuxHaven_MuxHavenIngress.bundle"
if test ! -e "$ingress_bundle" && test ! -L "$ingress_bundle"; then
    built_ingress="${BUILT_PRODUCTS_DIR:-}/MuxHaven_MuxHavenIngress.bundle"
    test -d "$built_ingress" && test ! -L "$built_ingress" \
        || fail 'a missing Ingress resource bundle'
    /bin/bash "$repository/scripts/app/stage-ingress-bundle.sh" \
        --source "$built_ingress" --destination "$ingress_bundle"
else
    /bin/bash "$repository/scripts/app/stage-ingress-bundle.sh" \
        --source "$ingress_bundle" --check
fi
# Keep Task 3's strict flat-products contract without following Archive symlinks.
products=$(mktemp -d "$TARGET_TEMP_DIR/host-support-inputs.XXXXXXXX")
trap '/bin/rm -rf "$products"' EXIT
/bin/cp -P "$contents/MacOS/muxhaven-host" "$products/muxhaven-host"
/bin/cp -P "$contents/Helpers/muxhaven-hook" "$products/muxhaven-hook"
/bin/cp -P "$contents/Helpers/muxhaven-agent" "$products/muxhaven-agent"
/bin/bash "$repository/scripts/app/stage-ingress-bundle.sh" \
    --source "$ingress_bundle" \
    --destination "$products/MuxHaven_MuxHavenIngress.bundle"
settings="$TARGET_TEMP_DIR/host-settings.json"
/usr/bin/python3 "$repository/scripts/app/write-host-settings.py" "$settings" \
    --configuration "$CONFIGURATION" \
    --architecture "$architecture" \
    --minimum-os "$MACOSX_DEPLOYMENT_TARGET" \
    --swift-language-version "$SWIFT_VERSION" \
    --parse-as-library \
    || fail 'to write normalized Host build settings'
# A previous incremental build may hold a stale key. Remove only this exact
# build product so the assembler can publish the current immutable runtime.
if test -e "$output" || test -L "$output"; then
    test -d "$output" && test ! -L "$output" || fail "an unsafe existing Host support app: $output"
    /bin/rm -rf "$output"
fi
/bin/bash "$repository/scripts/app/assemble-host-runtime.sh" \
    --repository "$repository" --products "$products" --output "$output" \
    --settings "$settings" --namespace org.muxhaven.local.app \
    || fail 'to assemble the Host support app'
# Xcode automatically signs the outer desktop after this post-build phase, and
# signing a tool executable does not seal the app bundle that contains it. Seal
# the nested support app inside-out in the current build's signing context so an
# archive never contains an unsigned support app. The separate Developer ID
# re-sign in package-dmg.sh remains the release qualification step.
case "${CODE_SIGNING_ALLOWED:-}" in
    NO)
        # An explicitly unsigned build has no signing context; leave the future
        # packaging re-sign required instead of inventing one here.
        ;;
    YES)
        identity=${EXPANDED_CODE_SIGN_IDENTITY:-}
        test -n "$identity" || fail 'a missing Xcode code-signing identity'
        options=()
        case "${ENABLE_HARDENED_RUNTIME:-}" in
            YES|true|TRUE) options=(--options runtime) ;;
        esac
        for target in "$output/Contents/Helpers/muxhaven-hook" \
                      "$output/Contents/Helpers/muxhaven-agent" \
                      "$output/Contents/MacOS/muxhaven-host" "$output"; do
            /usr/bin/codesign --force --sign "$identity" \
                ${options[@]+"${options[@]}"} "$target" \
                || fail "to sign the Host support app target: $target"
            /usr/bin/codesign --verify --strict --verbose=2 "$target" \
                || fail "to verify the signed Host support app target: $target"
        done
        /usr/bin/codesign --verify --deep --strict --verbose=2 "$output" \
            || fail 'to verify the sealed Host support app'
        ;;
    *) fail 'an unexpected Xcode code-signing state for the Host support app' ;;
esac
# Require the staged desktop helper before Xcode seals the enclosing app.
test -f "$repository/release/embed-observe-helper.sh" && test ! -L "$repository/release/embed-observe-helper.sh" \
    || fail 'a missing pinned observation-helper embed phase'
/bin/bash "$repository/release/embed-observe-helper.sh" \
    || fail 'to embed the pinned observation helper'
printf 'Assembled %s\n' "$output"
