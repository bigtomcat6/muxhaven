#!/bin/bash
set -euo pipefail
# Never pick up a project-local swift, codesign, cp or other tool from the caller's PATH.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
install=false
case "$#:$*" in
    0:) ;;
    1:--install) install=true ;;
    *) printf 'Usage: %s [--install]\n' "$0" >&2; exit 2 ;;
esac
fail() { printf 'Refusing %s\n' "$*" >&2; exit 1; }
test "$(uname -s)" = Darwin || fail 'to assemble a macOS app on another platform'
test ! -L "${BASH_SOURCE[0]}" || fail 'a symlinked build script'
root=$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)

# The explicit checkout/HOME anchors are trusted, not repaired. Refuse links and
# foreign ancestors, and require each destination directory itself to be non-public.
safe_directory() {
    local entry="$1" owner mode
    case "$entry" in /*) ;; *) fail "relative directory: $entry";; esac
    case "/$entry/" in */../*|*/./*) fail "noncanonical directory: $entry";; esac
    while :; do
        test -d "$entry" && test ! -L "$entry" || fail "unsafe directory: $entry"
        owner=$(stat -f %u "$entry")
        mode=$(stat -f %Lp "$entry")
        test "$owner" = "$EUID" || test "$owner" = 0 || fail "foreign directory: $entry"
        if test "$entry" = "$1" && (( (8#$mode & 0022) != 0 )); then
            test "$owner" = 0 && (( (8#$mode & 01000) != 0 )) || fail "writable directory: $entry"
        fi
        test "$entry" != / || break
        entry=$(dirname "$entry")
    done
}
safe_directory "$root"
build="$root/build"
if test -e "$build" || test -L "$build"; then
    safe_directory "$build"
else
    mkdir -m 700 "$build"
fi
output="$build/MuxHaven.app"
owned_app() {
    local app="$1" marker="$1/Contents/Resources/build-app-origin"
    safe_directory "$app"
    test -f "$marker" && test ! -L "$marker" || fail "unrecognized app: $app"
    test "$(stat -f %u "$marker")" = "$EUID" || fail "foreign app marker: $app"
    test "$(<"$marker")" = "$root" || fail "app from another checkout: $app"
    /usr/bin/codesign --verify --deep --strict "$app" || fail "modified app: $app"
}
if test -e "$output" || test -L "$output"; then owned_app "$output"; fi

# A live process and its replacement bundle can have different identities.
# This can break AppKit's remote file-panel connections until the app restarts.
assert_output_not_running() {
    local app_processes app_process_path mapped_status
    test -e "$output" || test -L "$output" || return 0
    # A managed Host staged outside this desktop may stay live. Any process still
    # mapping this desktop, its legacy Host/hook or its bundled support runtime
    # blocks replacement, including resources mapped without a matching argv.
    for app_process_path in \
        "$output/Contents/MacOS/MuxHavenMac" \
        "$output/Contents/MacOS/muxhaven-host" \
        "$output/Contents/Helpers/muxhaven-hook" \
        "$output/Contents/Helpers/muxhaven-agent" \
        "$output/Contents/Helpers/muxhaven-observe" \
        "$output/Contents/Helpers/MuxHavenHostRuntime.app/Contents/MacOS/muxhaven-host" \
        "$output/Contents/Helpers/MuxHavenHostRuntime.app/Contents/Helpers/muxhaven-hook" \
        "$output/Contents/Helpers/MuxHavenHostRuntime.app/Contents/Helpers/muxhaven-agent"; do
        if /usr/sbin/lsof -a -d txt -t "$app_process_path" >/dev/null 2>&1; then
            fail "to replace a running MuxHaven at $output; quit the GUI and stop the idle Host before building (no sessions were stopped)"
        fi
    done
    if /usr/sbin/lsof +D "$output" >/dev/null 2>&1; then
        fail "to replace a running MuxHaven at $output; quit the GUI and stop the idle Host before building (no sessions were stopped)"
    else
        mapped_status=$?
        test "$mapped_status" = 1 || fail 'to inspect mapped app resources'
    fi
    app_processes=$(/bin/ps -axww -o comm=) || fail 'to inspect running applications'
    while IFS= read -r app_process_path; do
        case "$app_process_path" in
            "$output/Contents/MacOS/MuxHavenMac"|"$output/Contents/MacOS/muxhaven-host"|\
            "$output/Contents/Helpers/muxhaven-hook"|\
            "$output/Contents/Helpers/muxhaven-agent"|\
            "$output/Contents/Helpers/muxhaven-observe"|\
            "$output/Contents/Helpers/MuxHavenHostRuntime.app/Contents/MacOS/muxhaven-host"|\
            "$output/Contents/Helpers/MuxHavenHostRuntime.app/Contents/Helpers/muxhaven-hook"|\
            "$output/Contents/Helpers/MuxHavenHostRuntime.app/Contents/Helpers/muxhaven-agent")
                fail "to replace a running MuxHaven at $output; quit the GUI and stop the idle Host before building (no sessions were stopped)"
                ;;
        esac
    done <<< "$app_processes"
}
assert_output_not_running

# Installation is deliberately no-clobber, even for an earlier local install.
applications=
if "$install"; then
    safe_directory "${HOME:?HOME is required for --install}"
    applications="$HOME/Applications"
    if test -e "$applications" || test -L "$applications"; then safe_directory "$applications"; fi
    test ! -e "$applications/MuxHaven.app" && test ! -L "$applications/MuxHaven.app" || fail 'to overwrite an existing installed app; move it aside first'
fi

# An exclusive lock prevents two builders from replacing each other's output.
lock="$build/.muxhaven-app-lock"
mkdir -m 700 "$lock" || fail 'a concurrent build or stale build lock'
stage=
install_stage=
previous=
published=false
source "$root/scripts/app/publication.sh"
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
stage=$(mktemp -d "$build/.muxhaven-app.XXXXXXXX")
rename_helper="$stage/exact-rename"
/usr/bin/xcrun swiftc -swift-version 6 "$root/scripts/app/exact-rename.swift" -o "$rename_helper"
/usr/bin/xcrun swift build --build-system native --disable-automatic-resolution --skip-update --package-path "$root" -c release --product MuxHavenMac
/usr/bin/xcrun swift build --build-system native --disable-automatic-resolution --skip-update --package-path "$root" -c release --product muxhaven-hook
/usr/bin/xcrun swift build --build-system native --disable-automatic-resolution --skip-update --package-path "$root" -c release --product muxhaven-host
/usr/bin/xcrun swift build --build-system native --disable-automatic-resolution --skip-update --package-path "$root" -c release --product muxhaven-agent
products=$(/usr/bin/xcrun swift build --build-system native --disable-automatic-resolution --skip-update --package-path "$root" -c release --show-bin-path)
# The observation helper is a separate, pinned Rust artifact. Its build inputs
# and Cargo output stay outside the Swift products directory and Host manifest.
observe="$build/rust-observe/local/muxhaven-observe"
/bin/bash "$root/scripts/app/build-observe-helper.sh" --repository "$root" --output "$observe"
toolchain=$(/usr/bin/xcrun swift --version 2>/dev/null | /usr/bin/head -n 1)
case "$toolchain" in *'Apple Swift version '*) ;; *) fail 'to determine the Swift toolchain version';; esac
toolchain="Apple Swift ${toolchain#*Apple Swift version }"
settings="$stage/host-settings.json"
/usr/bin/python3 "$root/scripts/app/write-host-settings.py" "$settings" \
    --configuration release --architecture "$(uname -m)" \
    --minimum-os 26.0 --swift-language-version 6 \
    --toolchain "$toolchain" \
    --parse-as-library \
    || fail 'to write normalized Host build settings'
app="$stage/MuxHaven.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources" "$app/Contents/Library/LaunchAgents"
cp "$products/MuxHavenMac" "$app/Contents/MacOS/"
cp "$products/muxhaven-host" "$app/Contents/MacOS/"
cp "$root/scripts/app/MuxHavenHost.plist" "$app/Contents/Library/LaunchAgents/"
cp "$products/muxhaven-hook" "$app/Contents/Helpers/"
cp "$products/muxhaven-agent" "$app/Contents/Helpers/"
/bin/bash "$root/scripts/app/stage-ingress-bundle.sh" \
    --source "$products/MuxHaven_MuxHavenIngress.bundle" \
    --destination "$app/Contents/Resources/MuxHaven_MuxHavenIngress.bundle"
cp "$observe" "$app/Contents/Helpers/muxhaven-observe"
chmod 755 "$app/Contents/Helpers/muxhaven-observe"
chmod 755 "$app/Contents/MacOS/muxhaven-host" "$app/Contents/MacOS/MuxHavenMac" \
    "$app/Contents/Helpers/muxhaven-hook" "$app/Contents/Helpers/muxhaven-agent"
cp "$root/scripts/app/Info.plist" "$app/Contents/Info.plist"
support="$app/Contents/Helpers/MuxHavenHostRuntime.app"
# Local ad-hoc builds must never share the production service namespace.
/bin/bash "$root/scripts/app/assemble-host-runtime.sh" \
    --repository "$root" --products "$products" --output "$support" \
    --settings "$settings" --namespace org.muxhaven.local.app.development
/usr/bin/ditto "$products/MuxHaven_MuxHavenMac.bundle" "$app/Contents/Resources/MuxHaven_MuxHavenMac.bundle"
/usr/bin/base64 -D -i "$root/scripts/app/AppIcon.icns.base64" -o "$app/Contents/Resources/AppIcon.icns"
printf '%s\n' "$root" > "$app/Contents/Resources/build-app-origin"
/usr/bin/python3 "$root/scripts/app/write-runtime-provenance.py" "$root" "$app/Contents/Resources/runtime-build.json"
/usr/bin/plutil -lint "$app/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$support/Contents/Helpers/muxhaven-hook"
/usr/bin/codesign --force --sign - "$support/Contents/Helpers/muxhaven-agent"
/usr/bin/codesign --force --sign - "$support/Contents/MacOS/muxhaven-host"
/usr/bin/codesign --force --sign - "$support"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$support"
/usr/bin/codesign --force --sign - "$app/Contents/Helpers/muxhaven-hook"
/usr/bin/codesign --force --sign - "$app/Contents/Helpers/muxhaven-agent"
/usr/bin/codesign --force --sign - "$app/Contents/Helpers/muxhaven-observe"
/usr/bin/codesign --force --sign - "$app/Contents/MacOS/muxhaven-host"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$app"
safe_directory "$build"
assert_output_not_running
publish_built_app
printf 'Built %s\n' "$output"

if "$install"; then
    safe_directory "$HOME"
    if test ! -e "$applications" && test ! -L "$applications"; then mkdir -m 700 "$applications"; fi
    safe_directory "$applications"
    test ! -e "$applications/MuxHaven.app" && test ! -L "$applications/MuxHaven.app" || fail 'an installed app appeared during assembly'
    install_stage=$(mktemp -d "$applications/.MuxHaven-install.XXXXXXXX")
    /usr/bin/ditto "$output" "$install_stage/MuxHaven.app"
    /usr/bin/codesign --verify --deep --strict "$install_stage/MuxHaven.app"
    test ! -e "$applications/MuxHaven.app" && test ! -L "$applications/MuxHaven.app" || fail 'an installed app appeared during copying'
    rename_exact "$install_stage/MuxHaven.app" "$applications/MuxHaven.app" || fail 'to publish the completed install'
    printf 'Installed %s\n' "$applications/MuxHaven.app"
fi
