#!/bin/bash
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
root=$(cd -P "$(dirname "$0")/../.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/muxhaven-app-test.XXXXXX")
scratch=$(cd -P "$scratch" && pwd)
trap 'rm -rf "$scratch"' EXIT
mkdir -m 700 "$scratch/home"
# The local build must use the same reviewed toolchain as Cloud without
# installing or changing the caller's default. Keep the test process-only scope.
rust_toolchain=${MUXHAVEN_RUST_TOOLCHAIN:-${RUSTUP_HOME:-$HOME/.rustup}/toolchains/1.100.1-aarch64-apple-darwin}
test -x "$rust_toolchain/bin/cargo" || {
    printf 'FAIL: pinned Rust toolchain is unavailable: %s\n' "$rust_toolchain" >&2
    exit 1
}
rust_cargo_home="$scratch/cargo"
export MUXHAVEN_RUST_TOOLCHAIN="$rust_toolchain"
export CARGO_HOME="$rust_cargo_home"
export HOME="$scratch/home"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
/usr/bin/python3 "$root/scripts/app/test-observe-packaging.py"

# Missing assembly must fail before any check can accidentally use a stale app.
test -f "$root/scripts/build-app.sh" || fail 'build script absent; no release app can be assembled'
/usr/bin/python3 "$root/scripts/app/test-running-app.py"

# Real release products, through a checkout alias with spaces, quotes and Unicode,
# and no developer tools on PATH (as when opened from the Dock).
ln -s "$root" "$scratch/checkout a'b 雪"
PATH=/nonexistent /bin/bash "$scratch/checkout a'b 雪/scripts/build-app.sh"
app="$root/build/MuxHaven.app"
test -x "$app/Contents/MacOS/MuxHavenMac" || fail 'missing app executable'
test -x "$app/Contents/Helpers/muxhaven-hook" || fail 'missing bundled hook'
test -x "$app/Contents/Helpers/muxhaven-agent" || fail 'missing bundled agent helper'
test -f "$app/Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources/ClaudeAgentOrchestrationPrompt.md" || fail 'missing agent orchestration prompt'
/usr/bin/codesign --verify --strict "$app/Contents/Helpers/muxhaven-agent"
test -x "$app/Contents/Helpers/muxhaven-observe" || fail 'missing bundled observation helper'
/usr/bin/codesign --verify --strict "$app/Contents/Helpers/muxhaven-observe"
/usr/bin/python3 "$root/scripts/app/check-observe-helper.py" "$app/Contents/Helpers/muxhaven-observe"
observe_libraries=$(/usr/bin/otool -L "$app/Contents/Helpers/muxhaven-observe")
case "$observe_libraries" in *'/opt/homebrew/'*|*'/usr/local/'*) fail 'observation helper links a developer-machine library';; esac
test -x "$app/Contents/MacOS/muxhaven-host" || fail 'missing background Host'
/usr/bin/plutil -lint "$app/Contents/Library/LaunchAgents/MuxHavenHost.plist"
/usr/bin/codesign --verify --strict "$app/Contents/MacOS/muxhaven-host"
host_libraries=$(/usr/bin/otool -L "$app/Contents/MacOS/muxhaven-host")
case "$host_libraries" in *'/opt/homebrew/'*|*'/usr/local/'*) fail 'Host links a developer-machine library';; esac
support="$app/Contents/Helpers/MuxHavenHostRuntime.app"
test -x "$support/Contents/MacOS/muxhaven-host" || fail 'missing bundled runtime Host'
test -x "$support/Contents/Helpers/muxhaven-hook" || fail 'missing bundled runtime hook'
test -x "$support/Contents/Helpers/muxhaven-agent" || fail 'missing bundled runtime agent helper'
test -f "$support/Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources/ClaudeAgentOrchestrationPrompt.md" || fail 'missing runtime agent orchestration prompt'
test -f "$support/Contents/Resources/host-build.json" || fail 'missing bundled Host manifest'
test ! -e "$support/Contents/Resources/runtime-build.json" || fail 'runtime inherited desktop provenance'
/usr/bin/plutil -lint "$support/Contents/Info.plist"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$support"
/usr/bin/codesign --verify --strict "$support/Contents/MacOS/muxhaven-host"
/usr/bin/codesign --verify --strict "$support/Contents/Helpers/muxhaven-hook"
/usr/bin/codesign --verify --strict "$support/Contents/Helpers/muxhaven-agent"
support_libraries=$(/usr/bin/otool -L "$support/Contents/MacOS/muxhaven-host")
case "$support_libraries" in *'/opt/homebrew/'*|*'/usr/local/'*) fail 'runtime Host links a developer-machine library';; esac
namespace=$(/usr/libexec/PlistBuddy -c 'Print :MuxHavenDeploymentNamespace' "$support/Contents/Info.plist") || fail 'runtime deployment namespace'
key=$(/usr/bin/python3 - "$support/Contents/Resources/host-build.json" <<'PY'
import json, re, sys
with open(sys.argv[1], encoding="utf-8") as source:
    manifest = json.load(source)
assert manifest["schema"] == 1 and manifest["inputsSchema"] == 1
key = manifest["key"]
assert re.fullmatch(r"[0-9a-f]{64}", key)
# Compiling the Rust helper and staging its artifact must stay outside the Host
# build-key inputs; only the independent Swift Host/Hook closure participates.
for entry in manifest["files"]:
    if entry["package"] == "root":
        assert not entry["path"].startswith(("rust/", "build/")), entry["path"]
assert not any(path.startswith(("rust/", "build/"))
               for path in manifest["settings"]["generatedInputs"])
print(key)
PY
) || fail 'invalid bundled Host manifest'
test "$namespace" = org.muxhaven.local.app.development || fail 'runtime namespace substitution'
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$support/Contents/Info.plist")" = "$namespace.hostruntime.$key" || fail 'runtime build-qualified identity'
label="$namespace.host.$key"
agent="$support/Contents/Library/LaunchAgents/$label.plist"
test -f "$agent" || fail 'missing build-qualified runtime agent'
/usr/bin/plutil -lint "$agent"
test "$(/usr/libexec/PlistBuddy -c 'Print :Label' "$agent")" = "$label" || fail 'runtime agent label'
test "$(/usr/libexec/PlistBuddy -c 'Print :BundleProgram' "$agent")" = Contents/MacOS/muxhaven-host || fail 'runtime agent program'
test "$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:1' "$agent")" = --namespace || fail 'runtime agent arguments'
test "$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:2' "$agent")" = "$namespace" || fail 'runtime agent namespace'
# The published support runtime stays private, with owner-only executables and
# metadata. Signing only adds its sealed signature resources.
test "$(stat -f %Lp "$support")" = 700 || fail 'public support runtime root'
for runtime_directory in Contents Contents/MacOS Contents/Helpers Contents/Resources \
    Contents/Library Contents/Library/LaunchAgents; do
    test "$(stat -f %Lp "$support/$runtime_directory")" = 700 || fail "public support runtime directory: $runtime_directory"
done
test "$(stat -f %Lp "$support/Contents/Info.plist")" = 600 || fail 'public support Info.plist'
test "$(stat -f %Lp "$support/Contents/Resources/host-build.json")" = 600 || fail 'public support manifest'
test "$(stat -f %Lp "$agent")" = 600 || fail 'public support agent'
test "$(stat -f %Lp "$support/Contents/MacOS/muxhaven-host")" = 700 || fail 'public support Host'
test "$(stat -f %Lp "$support/Contents/Helpers/muxhaven-hook")" = 700 || fail 'public support hook'
test "$(stat -f %Lp "$support/Contents/Helpers/muxhaven-agent")" = 700 || fail 'public support agent helper'
test "$(stat -f %Lp "$support/Contents/Resources/MuxHaven_MuxHavenIngress.bundle")" = 700 || fail 'public support prompt bundle'
test "$(stat -f %Lp "$support/Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources/ClaudeAgentOrchestrationPrompt.md")" = 600 || fail 'public support prompt'
test -f "$app/Contents/Resources/AppIcon.icns" || fail 'missing icon'
localized_resources="$app/Contents/Resources/MuxHaven_MuxHavenMac.bundle"
# Swift Build emits a native macOS bundle; SwiftPM's native backend uses a flat bundle.
if test -d "$localized_resources/Contents/Resources"; then localized_resources="$localized_resources/Contents/Resources"; fi
test -f "$localized_resources/en.lproj/Localizable.strings" || fail 'missing English resources'
test -f "$localized_resources/zh-Hans.lproj/Localizable.strings" || fail 'missing Chinese resources'
# Resources belong only in Contents/Resources, including after relocation.
test ! -e "$app/MuxHaven_MuxHavenMac.bundle" && test ! -L "$app/MuxHaven_MuxHavenMac.bundle" || fail 'resource bundle at app root'
/usr/bin/plutil -lint "$app/Contents/Info.plist"
plist="$app/Contents/Info.plist"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist")" = MuxHavenMac || fail 'executable metadata'
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" = org.muxhaven.local.app.development || fail 'local identifier'
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" = "$namespace" || fail 'desktop namespace does not match support runtime'
test "$namespace" != org.muxhaven.local.app || fail 'local runtime claimed the production namespace'
legacy_agent="$app/Contents/Library/LaunchAgents/MuxHavenHost.plist"
test "$(/usr/libexec/PlistBuddy -c 'Print :Label' "$legacy_agent")" = "$namespace.host" || fail 'legacy agent label namespace'
test "$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:2' "$legacy_agent")" = "$namespace" || fail 'legacy agent namespace'
test "$namespace" != org.muxhaven.local.app || fail 'legacy agent claimed the production namespace'
test "$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$plist")" = 26.0 || fail 'deployment minimum'
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleLocalizations:0' "$plist")" = en || fail 'English localization'
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleLocalizations:1' "$plist")" = zh-Hans || fail 'Chinese localization'
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$plist")" = AppIcon.icns || fail 'icon metadata'
header=$(/usr/bin/od -An -tx1 -N4 "$app/Contents/Resources/AppIcon.icns")
test "${header// /}" = 69636e73 || fail 'not an ICNS file'
/usr/bin/sips -g pixelWidth -g pixelHeight "$app/Contents/Resources/AppIcon.icns"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$app"
/usr/bin/codesign --verify --strict --verbose=2 "$app/Contents/Helpers/muxhaven-hook"
/usr/bin/codesign --verify --strict --verbose=2 "$app/Contents/Helpers/muxhaven-agent"
# The nested support app remains independently signed after the desktop seal.
/usr/bin/codesign --verify --deep --strict --verbose=2 "$support"
/usr/bin/codesign --verify --strict --verbose=2 "$support/Contents/MacOS/muxhaven-host"
/usr/bin/codesign --verify --strict --verbose=2 "$support/Contents/Helpers/muxhaven-agent"
commands=$(/usr/bin/otool -l "$app/Contents/Helpers/muxhaven-hook")
case "$commands" in *AppKit*|*Metal*|*CoreText*|*SwiftTerm*) fail 'hook links a forbidden UI framework';; esac
printf '%s\n' "$commands"

# Copy the signed deliverable away from the checkout without launching it.
relocated="$scratch/relocated a'b 雪/MuxHaven.app"
mkdir -p "$(dirname "$relocated")"
/usr/bin/ditto "$app" "$relocated"
test ! -e "$relocated/MuxHaven_MuxHavenMac.bundle" && test ! -L "$relocated/MuxHaven_MuxHavenMac.bundle" || fail 'relocated resource bundle at app root'
/usr/bin/codesign --verify --deep --strict --verbose=2 "$relocated"
/usr/bin/codesign --verify --strict --verbose=2 "$relocated/Contents/Helpers/muxhaven-hook"
/usr/bin/codesign --verify --strict --verbose=2 "$relocated/Contents/Helpers/muxhaven-agent"
test -x "$relocated/Contents/Helpers/muxhaven-observe" || fail 'missing relocated observation helper'
/usr/bin/codesign --verify --strict --verbose=2 "$relocated/Contents/Helpers/muxhaven-observe"
relocated_support="$relocated/Contents/Helpers/MuxHavenHostRuntime.app"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$relocated_support"
/usr/bin/codesign --verify --strict --verbose=2 "$relocated_support/Contents/Helpers/muxhaven-hook"
/usr/bin/codesign --verify --strict --verbose=2 "$relocated_support/Contents/Helpers/muxhaven-agent"
/usr/bin/codesign --verify --strict --verbose=2 "$relocated_support/Contents/MacOS/muxhaven-host"
/usr/bin/diff -r "$app/Contents/Resources" "$relocated/Contents/Resources"
/usr/bin/diff -r "$support/Contents" "$relocated_support/Contents"
test "$(stat -f %Lp "$relocated_support")" = 700 || fail 'relocated support runtime root mode'
test "$(stat -f %Lp "$relocated_support/Contents/Info.plist")" = 600 || fail 'relocated support Info.plist mode'
test "$(stat -f %Lp "$relocated_support/Contents/Resources/host-build.json")" = 600 || fail 'relocated support manifest mode'
test "$(stat -f %Lp "$relocated_support/Contents/MacOS/muxhaven-host")" = 700 || fail 'relocated support Host mode'
test "$(stat -f %Lp "$relocated_support/Contents/Helpers/muxhaven-hook")" = 700 || fail 'relocated support hook mode'
test "$(stat -f %Lp "$relocated_support/Contents/Helpers/muxhaven-agent")" = 700 || fail 'relocated support agent helper mode'
test "$(stat -f %Lp "$relocated_support/Contents/Resources/MuxHaven_MuxHavenIngress.bundle")" = 700 || fail 'relocated support prompt bundle mode'
test "$(stat -f %Lp "$relocated_support/Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources/ClaudeAgentOrchestrationPrompt.md")" = 600 || fail 'relocated support prompt mode'

# Exercise the owner's actual Strings resolver in a Foundation-only executable,
# not the app entry point, with only the relocated resources available to it.
# Strings names automation reason types, so compile the production files that
# declare them instead of substituting probe-only copies.
products=$(/usr/bin/xcrun swift build --build-system native --disable-automatic-resolution --skip-update --package-path "$root" -c release --show-bin-path)
probe="$scratch/resource-check.app"
mkdir -p "$probe/Contents/MacOS" "$probe/Contents/Resources"
cp "$relocated/Contents/Info.plist" "$probe/Contents/Info.plist"
/usr/bin/ditto "$relocated/Contents/Resources/MuxHaven_MuxHavenMac.bundle" "$probe/Contents/Resources/MuxHaven_MuxHavenMac.bundle"
if test -d "$products/Modules"; then
    modules="$products/Modules"
    core_objects=("$products/MuxHavenCore.build/"*.o)
else
    modules="$products"
    core_objects=("$products/MuxHavenCore.o")
fi
/usr/bin/xcrun swiftc -swift-version 6 -I "$modules" \
    "$root/Apps/MuxHavenMac/Strings.swift" "$root/Apps/MuxHavenMac/Views/StatusIndicatorSpec.swift" \
    "$root/Apps/MuxHavenMac/ClaudeCodePresentation.swift" \
    "$root/Apps/MuxHavenMac/SSHObservationClient.swift" \
    "$root/Apps/MuxHavenMac/Automations/AutomationsPresentation.swift" \
    "$root/Apps/MuxHavenMac/Automations/AutomationsModel.swift" \
    "$root/Apps/MuxHavenMac/Automations/AutomationsEditorModel.swift" \
    "$root/scripts/app/resource-check.swift" \
    "${core_objects[@]}" -o "$probe/Contents/MacOS/MuxHavenMac"
/usr/bin/codesign --force --sign - "$probe"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$probe"
PATH=/nonexistent "$probe/Contents/MacOS/MuxHavenMac" en -AppleLanguages '(en)'
PATH=/nonexistent "$probe/Contents/MacOS/MuxHavenMac" zh-Hans -AppleLanguages '(zh-Hans)'

# Refusals run in a synthetic checkout; no install invocation or user paths.
fixture="$scratch/fixture a'b 雪"
mkdir -p "$fixture/scripts/app"
cp "$root/scripts/build-app.sh" "$fixture/scripts/"
reject() {
    local output
    if output=$(PATH=/nonexistent /bin/bash "$fixture/scripts/build-app.sh" "$@" 2>&1); then
        fail "unsafe invocation accepted: $*"
    fi
    case "$output" in *'Refusing '*|*'Usage:'*) ;; *) fail "unexpected refusal: $output";; esac
}
reject --unexpected
reject extra arguments
mkdir "$scratch/untouched"
printf 'preserve\n' > "$scratch/untouched/sentinel"
ln -s "$scratch/untouched" "$fixture/build"
reject
test "$(<"$scratch/untouched/sentinel")" = preserve || fail 'symlink target changed'
rm "$fixture/build"
mkdir "$fixture/build"
ln -s "$scratch/untouched" "$fixture/build/MuxHaven.app"
reject
rm "$fixture/build/MuxHaven.app"
mkdir "$fixture/build/MuxHaven.app"
printf 'preserve\n' > "$fixture/build/MuxHaven.app/sentinel"
reject
test "$(<"$fixture/build/MuxHaven.app/sentinel")" = preserve || fail 'untrusted app overwritten'
test ! -e "$HOME/Applications" || fail 'default build installed into HOME'
printf 'PASS: standard release layout, immutable nested Host runtime, relocated signatures/resources, owner Strings in both languages, icon, metadata, hook isolation, short PATH and safe refusals\n'
