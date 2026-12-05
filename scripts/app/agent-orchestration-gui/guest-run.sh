#!/bin/bash
# Guest-side driver for the isolated agent-orchestration GUI acceptance check.
#
# This file runs only inside the disposable Tart guest. It builds or accepts a
# packaged app, prepares synthetic Claude/OpenCode executables and an isolated
# home, then runs a generated XCUITest against the real app window.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}
blocked() {
    printf 'BLOCKED: %s\n' "$*" >&2
    exit 77
}

fixture_dir=$(cd -P "$(dirname "$0")" && pwd -P)
repo=${TART_CI_SOURCE_DIR:-$(cd -P "$fixture_dir/../../.." && pwd -P)}
test -d "$repo" && test ! -L "$repo" || fail "unsafe repository: $repo"
artifacts=${TART_CI_ARTIFACTS_DIR:-"$repo/tart-ci-results/manual-$(date +%Y%m%dT%H%M%S)-$$"}
mkdir -p "$artifacts"
artifacts=$(cd -P "$artifacts" && pwd -P)

mode=run
provided_app=
while (($#)); do
    case "$1" in
        --mode) mode=${2:?missing mode}; shift 2 ;;
        --app) provided_app=${2:?missing app}; shift 2 ;;
        *) fail "unknown guest option: $1" ;;
    esac
done
case "$mode" in
    inspect|prepare|run|manual) ;;
    *) fail "unknown mode: $mode" ;;
esac

config_dir=/tmp/muxhaven-agent-orchestration-gui
short_tmp=/tmp/muxhaven-gui-tmp
test ! -L "$config_dir" || fail "unsafe fixed configuration directory: $config_dir"
test ! -L "$short_tmp" || fail "unsafe temporary directory: $short_tmp"
rm -rf -- "$config_dir" "$short_tmp"
mkdir -m 700 "$config_dir" "$short_tmp"
mkdir -m 700 "$config_dir/state" "$config_dir/state/children" "$config_dir/state/tmp" \
    "$config_dir/root" "$config_dir/root/child-alpha" "$config_dir/root/child-beta" \
    "$config_dir/home" "$config_dir/bin" "$config_dir/app" "$config_dir/project"
state="$config_dir/state"
home="$config_dir/home"
bin="$config_dir/bin"
root="$config_dir/root"
# CFFIXED_USER_HOME supplies an empty home. Foundation and the Host expect the
# standard Library directories to exist before publishing managed state.
mkdir -p "$home/Library"
mkdir -m 700 "$home/Library/Application Support" "$home/Library/Caches" \
    "$home/Library/Preferences" "$home/Library/Logs" "$home/Tmp"
config="$config_dir/config.json"

cleanup() {
    status=$?
    set +e
    if [ -d "$state" ]; then
        /bin/cp -R "$state" "$artifacts/gui-fixture-state" 2>/dev/null || true
    fi
    if [ -n "${app:-}" ] && [ -d "$app" ]; then
        /usr/bin/ps -axww -o pid=,comm= > "$artifacts/processes-after.txt" 2>&1 || true
    fi
    /bin/rm -rf -- "$config_dir" "$short_tmp"
    exit "$status"
}
trap cleanup EXIT INT TERM

{
    printf 'mode=%s\n' "$mode"
    printf 'repository=%s\n' "$repo"
    /usr/bin/sw_vers
    printf '\nXcode:\n'
    /usr/bin/xcodebuild -version 2>&1 || true
    printf '\nxcode-select:\n'
    /usr/bin/xcode-select -p 2>&1 || true
    printf '\nuser:\n'
    /usr/bin/whoami
    /usr/bin/id
    printf '\nGUI session:\n'
    /bin/launchctl print "gui/$(/usr/bin/id -u)" 2>&1 | /usr/bin/sed -n '1,18p'
    printf '\narchitecture:\n'
    /usr/bin/uname -m
    printf '\nHosts and terminals before the fixture:\n'
    /usr/bin/pgrep -fl 'MuxHaven|muxhaven-host|muxhaven-agent' 2>&1 || true
    printf '\ndisk:\n'
    /bin/df -h "$artifacts" 2>&1
} > "$artifacts/guest-context.txt"

for required in \
    "$repo/Apps/MuxHavenAgent/MuxHavenAgentMain.swift" \
    "$repo/Apps/MuxHavenMac/Views/AgentFamilyPanel.swift" \
    "$repo/Apps/MuxHavenMac/AppModel+AgentOrchestration.swift" \
    "$repo/Packages/MuxHavenIngress/Sources/MuxHavenIngress/Resources/ClaudeAgentOrchestrationPrompt.md" \
    "$repo/Packages/MuxHavenCore/Sources/MuxHavenCore/AgentOrchestration.swift"; do
    test -f "$required" && test ! -L "$required" || blocked "source integration is incomplete: missing $required"
done
grep -q '"New Main Session"' "$repo/Apps/MuxHavenMac/Resources/en.lproj/Localizable.strings" \
    || blocked 'source integration is incomplete: the English New Main Session action is absent'
grep -q 'agent-family-panel' "$repo/Apps/MuxHavenMac/Views/AgentFamilyPanel.swift" \
    || blocked 'source integration is incomplete: the agent family panel has no accessibility identifier'

find_helper() {
    local candidate
    for candidate in \
        "$1/Contents/Helpers/muxhaven-agent" \
        "$1/Contents/Helpers/MuxHavenHostRuntime.app/Contents/Helpers/muxhaven-agent" \
        "$1/Contents/MacOS/muxhaven-agent"; do
        if [ -f "$candidate" ] && [ -x "$candidate" ] && [ ! -L "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

find_prompt() {
    local candidate
    for candidate in \
        "$1/Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources/ClaudeAgentOrchestrationPrompt.md" \
        "$1/Contents/Helpers/MuxHavenHostRuntime.app/Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources/ClaudeAgentOrchestrationPrompt.md"; do
        if [ -f "$candidate" ] && [ ! -L "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

verify_app() {
    local candidate=$1 helper prompt localizations
    test -x "$candidate/Contents/MacOS/MuxHavenMac" || fail "app executable is missing: $candidate"
    test -x "$candidate/Contents/MacOS/muxhaven-host" || fail "Host executable is missing: $candidate"
    test -f "$candidate/Contents/Info.plist" || fail "app Info.plist is missing: $candidate"
    helper=$(find_helper "$candidate") \
        || blocked "the app does not contain the muxhaven-agent helper: $candidate"
    prompt=$(find_prompt "$candidate") \
        || blocked "the app does not contain the orchestration prompt resource: $candidate"
    localizations=$(find "$candidate" -type f -path '*/en.lproj/Localizable.strings' -print -quit 2>/dev/null || true)
    if [ -z "$localizations" ] || ! grep -q '"New Main Session"' "$localizations"; then
        blocked "the app resources do not contain the English New Main Session action: $candidate"
    fi
    if ! /usr/bin/grep -aq 'agent-family-panel' "$candidate/Contents/MacOS/MuxHavenMac"; then
        blocked "the app executable does not contain the agent family panel identifier: $candidate"
    fi
    printf 'agent helper: %s\norchestration prompt: %s\n' "$helper" "$prompt"
}

app=
if [ -n "$provided_app" ]; then
    case "$provided_app" in
        /*) app=$provided_app ;;
        *) app="$repo/$provided_app" ;;
    esac
fi
if [ -z "$app" ] && [ -d "$repo/build/MuxHaven.app" ]; then
    app="$repo/build/MuxHaven.app"
fi
if [ -n "$app" ] && [ -d "$app" ]; then
    app=$(cd -P "$app" && pwd -P)
fi

if [ "$mode" = inspect ]; then
    if [ -z "$app" ] || [ ! -d "$app" ]; then
        blocked 'no packaged app was supplied or found at build/MuxHaven.app; run with --app or use prepare after integration'
    fi
    verify_app "$app"
    printf 'INSPECT OK: %s\n' "$app"
    exit 0
fi

if [ -z "$app" ] || [ ! -d "$app" ]; then
    app="$config_dir/app/MuxHaven.app"
    swift_log="$artifacts/swift-build.log"
    : > "$swift_log"

    # The independent offline lane supplies bare mirrors for the pinned public
    # SwiftPM closure. Run it before resolution only when it was included in the
    # source snapshot; it never edits tracked files or global Git config.
    offline_swift="$repo/.build/orchestration-tart-input/swift"
    if [ -f "$offline_swift/preamble.sh" ] && [ ! -L "$offline_swift/preamble.sh" ]; then
        export MUXHAVEN_OFFLINE_SWIFT_FIXTURE="$offline_swift"
        {
            source "$offline_swift/preamble.sh"
            /usr/bin/xcrun swift package --package-path "$repo" resolve
        } >> "$artifacts/offline-swift.log" 2>&1 || {
            tail -n 40 "$artifacts/offline-swift.log" >&2
            blocked 'the prepared offline SwiftPM fixture could not resolve the pinned dependencies'
        }
        printf 'Resolved SwiftPM dependencies from the offline fixture\n'
    fi

    build_product() {
        local product=$1
        printf 'Building %s\n' "$product"
        /usr/bin/xcrun swift build --build-system native --disable-automatic-resolution --skip-update \
            --package-path "$repo" -c debug --product "$product" >> "$swift_log" 2>&1
    }
    if ! build_product MuxHavenMac; then
        if grep -Eq 'Could not resolve host|Failed to clone|unable to access|Repository not found' "$swift_log"; then
            blocked 'SwiftPM dependencies are not available offline; provide the prepared pinned checkout with --include or pass --app'
        fi
        tail -n 40 "$swift_log" >&2
        fail 'SwiftPM could not build MuxHavenMac'
    fi
    build_product muxhaven-host || { tail -n 40 "$swift_log" >&2; fail 'SwiftPM could not build muxhaven-host'; }
    build_product muxhaven-hook || { tail -n 40 "$swift_log" >&2; fail 'SwiftPM could not build muxhaven-hook'; }
    build_product muxhaven-agent || { tail -n 40 "$swift_log" >&2; fail 'SwiftPM could not build muxhaven-agent'; }
    products=$(/usr/bin/xcrun swift build --build-system native --disable-automatic-resolution --skip-update \
        --package-path "$repo" -c debug --show-bin-path) || fail 'SwiftPM did not report its product directory'

    # Xcode 27's native SwiftPM build can place executables in the show-bin-path
    # and resource bundles under .build/out/Products/Debug. Stage the exact files
    # into one product directory so neither path convention can hide a resource.
    stage="$config_dir/products"
    mkdir -m 700 "$stage"
    find_product() {
        local name=$1 candidate
        for candidate in "$products" "$repo/.build/out/Products/Debug" \
            "$repo/.build/debug" "$repo/.build/arm64-apple-macosx/debug"; do
            if [ -e "$candidate/$name" ]; then
                printf '%s\n' "$candidate/$name"
                return 0
            fi
        done
        candidate=$(find "$repo/.build" -name "$name" -print -quit 2>/dev/null || true)
        if [ -n "$candidate" ] && [ -e "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
        return 1
    }
    stage_product() {
        local name=$1 source marker
        source=
        case "$name" in
            MuxHaven_MuxHavenIngress.bundle)
                marker=$(find "$repo/.build" -type f -name ClaudeAgentOrchestrationPrompt.md \
                    -print -quit 2>/dev/null || true)
                case "$marker" in
                    */Contents/Resources/ClaudeAgentOrchestrationPrompt.md)
                        source=${marker%/Contents/Resources/ClaudeAgentOrchestrationPrompt.md} ;;
                    */ClaudeAgentOrchestrationPrompt.md)
                        source=${marker%/ClaudeAgentOrchestrationPrompt.md} ;;
                esac
                ;;
            MuxHaven_MuxHavenMac.bundle)
                marker=$(find "$repo/.build" -type f -name Localizable.strings \
                    -path '*/MuxHaven_MuxHavenMac.bundle/*' -print -quit 2>/dev/null || true)
                case "$marker" in
                    */Contents/Resources/en.lproj/Localizable.strings)
                        source=${marker%/Contents/Resources/en.lproj/Localizable.strings} ;;
                    */en.lproj/Localizable.strings)
                        source=${marker%/en.lproj/Localizable.strings} ;;
                esac
                ;;
        esac
        if [ -z "$source" ]; then
            source=$(find_product "$name") || fail "the SwiftPM product is missing: $name"
        fi
        if [ -d "$source" ]; then
            if [ -d "$source/Contents" ]; then
                /usr/bin/ditto "$source" "$stage/$name"
            else
                # A flat SwiftPM resource bundle must become a native macOS
                # bundle before the existing Host assembler and Bundle lookup.
                mkdir -m 700 -p "$stage/$name/Contents/Resources"
                if [ -f "$source/Info.plist" ]; then
                    /bin/cp "$source/Info.plist" "$stage/$name/Contents/Info.plist"
                fi
                for item in "$source"/*; do
                    [ -e "$item" ] || continue
                    [ "$(basename "$item")" = Info.plist ] && continue
                    /bin/cp -R "$item" "$stage/$name/Contents/Resources/"
                done
            fi
        else
            /bin/cp "$source" "$stage/$name"
        fi
    }
    for product in MuxHavenMac muxhaven-host muxhaven-hook muxhaven-agent \
        MuxHaven_MuxHavenMac.bundle MuxHaven_MuxHavenIngress.bundle; do
        stage_product "$product"
    done
    ls -la "$stage" > "$artifacts/swift-products.txt" 2>&1 || true
    find "$repo/.build" -name ClaudeAgentOrchestrationPrompt.md -print > "$artifacts/prompt-candidates.txt" 2>&1 || true
    find "$stage/MuxHaven_MuxHavenIngress.bundle" -maxdepth 4 -ls >> "$artifacts/prompt-candidates.txt" 2>&1 || true
    test -f "$stage/MuxHaven_MuxHavenIngress.bundle/Contents/Resources/ClaudeAgentOrchestrationPrompt.md" \
        || blocked 'the SwiftPM Ingress resource bundle has no orchestration prompt; app/Host packaging integration is incomplete'
    /bin/rm -rf "$stage/MuxHaven_MuxHavenIngress.bundle/Contents/_CodeSignature"
    products="$stage"

    mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources" \
        "$app/Contents/Library/LaunchAgents"
    /bin/cp "$products/MuxHavenMac" "$app/Contents/MacOS/MuxHavenMac"
    /bin/cp "$products/muxhaven-host" "$app/Contents/MacOS/muxhaven-host"
    /bin/cp "$products/muxhaven-hook" "$app/Contents/Helpers/muxhaven-hook"
    /bin/cp "$products/muxhaven-agent" "$app/Contents/Helpers/muxhaven-agent"
    /bin/cp "$repo/scripts/app/Info.plist" "$app/Contents/Info.plist"
    /bin/cp "$repo/scripts/app/MuxHavenHost.plist" "$app/Contents/Library/LaunchAgents/MuxHavenHost.plist"
    /usr/bin/ditto "$products/MuxHaven_MuxHavenMac.bundle" "$app/Contents/Resources/MuxHaven_MuxHavenMac.bundle"
    /usr/bin/ditto "$products/MuxHaven_MuxHavenIngress.bundle" "$app/Contents/Resources/MuxHaven_MuxHavenIngress.bundle"
    /bin/rm -rf "$app/Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/_CodeSignature"
    /usr/bin/base64 -D -i "$repo/scripts/app/AppIcon.icns.base64" -o "$app/Contents/Resources/AppIcon.icns"
    printf '%s\n' "$repo" > "$app/Contents/Resources/build-app-origin"

    settings="$config_dir/host-settings.json"
    /usr/bin/python3 "$repo/scripts/app/write-host-settings.py" "$settings" \
        --configuration debug --architecture "$(/usr/bin/uname -m)" \
        --minimum-os 26.0 --swift-language-version 6 --parse-as-library >/dev/null
    /bin/bash "$repo/scripts/app/assemble-host-runtime.sh" \
        --repository "$repo" --products "$products" --output "$app/Contents/Helpers/MuxHavenHostRuntime.app" \
        --settings "$settings" --namespace org.muxhaven.local.app.development >> "$artifacts/assemble-host-runtime.log" 2>&1 \
        || { tail -n 40 "$artifacts/assemble-host-runtime.log" >&2; fail 'the Host support runtime could not be assembled'; }

    support="$app/Contents/Helpers/MuxHavenHostRuntime.app"
    /usr/bin/codesign --force --sign - "$support/Contents/Helpers/muxhaven-hook" >/dev/null
    /usr/bin/codesign --force --sign - "$support/Contents/Helpers/muxhaven-agent" >/dev/null
    /usr/bin/codesign --force --sign - "$support/Contents/MacOS/muxhaven-host" >/dev/null
    /usr/bin/codesign --force --sign - "$support" >/dev/null
    /usr/bin/codesign --force --sign - "$app/Contents/Helpers/muxhaven-hook" >/dev/null
    /usr/bin/codesign --force --sign - "$app/Contents/Helpers/muxhaven-agent" >/dev/null
    /usr/bin/codesign --force --sign - "$app/Contents/MacOS/muxhaven-host" >/dev/null
    /usr/bin/codesign --force --sign - "$app" >/dev/null
    /usr/bin/codesign --verify --deep --strict "$app" || fail 'the assembled debug app failed signature verification'
    printf 'Assembled debug app: %s\n' "$app" > "$artifacts/debug-app.txt"
    {
        printf '%s\n' '== desktop Info.plist =='
        /usr/bin/plutil -p "$app/Contents/Info.plist"
        printf '%s\n' '== support Info.plist =='
        /usr/bin/plutil -p "$support/Contents/Info.plist"
        printf '%s\n' '== support signature =='
        /usr/bin/codesign --display --verbose=4 "$support"
        printf '%s\n' '== support verify =='
        /usr/bin/codesign --verify --deep --strict --verbose=4 "$support"
        printf '%s\n' '== support tree =='
        find "$support" -maxdepth 6 -ls
    } > "$artifacts/support-diagnostics.txt" 2>&1 || true
fi

verify_app "$app"

# A synthetic provider bin and login profile keep the fixture off every real
# account and configuration. HOME/CFFIXED_USER_HOME are isolated per run.
/bin/cp "$fixture_dir/fixtures/claude" "$bin/claude"
/bin/cp "$fixture_dir/fixtures/opencode" "$bin/opencode"
chmod 700 "$bin/claude" "$bin/opencode"

# Reuse the maintained in-repo OpenCode service fixture as the synthetic
# provider. It is test-only code, not a production parser or a real account.
/usr/bin/python3 - "$repo/Packages/MuxHavenHost/Tests/MuxHavenHostTests/Support/OpenCodeServiceFixture.swift" \
    "$state/opencode-service.py" <<'PY'
import sys
import textwrap
from pathlib import Path

source = Path(sys.argv[1]).read_text(encoding='utf-8')
start = source.find('let python = #"""')
if start < 0:
    raise SystemExit('OpenCode test fixture source marker is missing')
start += len('let python = #"""')
end = source.find('"""#', start)
if end < 0:
    raise SystemExit('OpenCode test fixture terminator is missing')
code = textwrap.dedent(source[start:end])
needle = "{'id':'ses_home','location':{'directory':os.getcwd()}}"
replacement = "{'id':'ses_'+os.urandom(8).hex(),'location':{'directory':os.getcwd()}}"
if needle not in code:
    raise SystemExit('OpenCode test fixture create response shape changed')
code = code.replace(needle, replacement, 1)
Path(sys.argv[2]).write_text(code, encoding='utf-8')
PY
chmod 600 "$state/opencode-service.py"
helper=$(find_helper "$app")
/bin/cp "$helper" "$bin/muxhaven-agent"
chmod 700 "$bin/muxhaven-agent"
cat > "$home/.zprofile" <<EOF
export PATH="$bin:/usr/bin:/bin:/usr/sbin:/sbin"
EOF
cp "$home/.zprofile" "$home/.zshrc"

bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
test -n "$bundle_id" || fail "the fixture app has no bundle identifier: $app"
/usr/bin/python3 - "$config" "$app" "$bundle_id" "$state" "$home" "$bin" "$root" <<'PY'
import json
import sys

path, app, bundle_id, state, home, bin_directory, root = sys.argv[1:8]
value = {
    "appPath": app,
    "bundleIdentifier": bundle_id,
    "prelaunched": False,
    "stateDirectory": state,
    "homeDirectory": home,
    "binDirectory": bin_directory,
    "fixtureRoot": root,
}
with open(path, "w", encoding="utf-8") as destination:
    json.dump(value, destination, sort_keys=True)
    destination.write("\n")
PY
chmod 600 "$config"

prepare_marker() {
    /usr/bin/python3 - "$state" "$app" <<'PY'
import json
import sys

state, app = sys.argv[1:3]
with open(state + '/prepared.json', 'w', encoding='utf-8') as destination:
    json.dump({"app": app}, destination, sort_keys=True)
    destination.write('\n')
PY
}
prepare_marker

if [ "$mode" = prepare ]; then
    printf 'PREPARE OK: %s\n' "$app"
    exit 0
fi
if [ "$mode" = manual ]; then
    export MUXHAVEN_GUI_PRELAUNCH=1
fi

# Refuse to choose a running app or unrelated Host as this fixture's subject.
if /usr/bin/pgrep -f "$app/Contents/MacOS/MuxHavenMac" >/dev/null 2>&1; then
    fail "the fixture app is already running: $app"
fi
if /usr/bin/pgrep -f 'MuxHavenHostRuntime.app/Contents/MacOS/muxhaven-host' >/dev/null 2>&1; then
    blocked 'a background MuxHaven Host is already running in this guest; the fixture will not stop or reuse it'
fi

"$fixture_dir/make-ui-test-project.sh" "$config_dir/project" > "$artifacts/ui-test-project.log" 2>&1 \
    || { cat "$artifacts/ui-test-project.log" >&2; fail 'the disposable UI-test project could not be prepared'; }

# Launch through LaunchServices, not testmanagerd. XCUITest's automatic launch
# runs the app with testmanagerd's long per-test cache root, which cannot hold
# the Host's UNIX socket. The generated test attaches to this process instead.
if [ "${MUXHAVEN_GUI_PRELAUNCH:-0}" = 1 ]; then
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app" > "$artifacts/lsregister.log" 2>&1 || true
    /usr/bin/open -n -a "$app" \
        --env "HOME=$home" --env "CFFIXED_USER_HOME=$home" \
        --env "PATH=$bin:/usr/bin:/bin:/usr/sbin:/sbin" --env "TMPDIR=/tmp" \
        --env "LANG=en_US.UTF-8" --env "LC_ALL=en_US.UTF-8" \
        --env "MUXHAVEN_GUI_STATE=$state" --env "MUXHAVEN_GUI_ROOT=$root" \
        --env "FAKE_MODE=wire" --env "FAKE_VERSION=2.2.7" \
        --env "FAKE_EVENTS=$state/opencode-events.log" \
        --env "FAKE_STAGES=$state/opencode-stages.log" \
        --env "FAKE_COMMENT_INTERVAL=1" \
        --args -AppleLanguages '(en)' -AppleLocale en_US > "$artifacts/open-app.log" 2>&1 \
        || { cat "$artifacts/open-app.log" >&2; fail 'the packaged app could not be launched through LaunchServices'; }
    for _ in $(seq 1 200); do
        if /usr/bin/pgrep -f "MuxHaven.app/Contents/MacOS/MuxHavenMac" >/dev/null 2>&1; then break; fi
        sleep 0.1
    done
    /usr/bin/pgrep -f "MuxHaven.app/Contents/MacOS/MuxHavenMac" > "$artifacts/prelaunch-pids.txt" 2>&1 \
        || fail 'the packaged app did not start through LaunchServices'
    sleep 1
    app_pid=$(head -n 1 "$artifacts/prelaunch-pids.txt")
    /bin/kill -0 "$app_pid" 2>/dev/null || fail "the prelaunched app exited before the UI test: pid $app_pid"
fi
if [ "$mode" = manual ]; then
    printf 'MANUAL READY\n'
    printf 'app=%s\nstate=%s\nhome=%s\nartifacts=%s\n' "$app" "$state" "$home" "$artifacts"
    printf 'Interact with the app in this guest window. Press Ctrl-C when the evidence is complete.\n'
    hold=${MUXHAVEN_GUI_MANUAL_HOLD_SECONDS:-0}
    if (( hold > 0 )); then
        sleep "$hold"
    else
        while :; do sleep 30; done
    fi
fi

result_bundle=${TART_CI_RESULT_BUNDLE:-"$artifacts/TestResults.xcresult"}
rm -rf -- "$result_bundle"
mkdir -p "$(dirname "$result_bundle")"
printf 'Running generated XCUITest against %s\n' "$app"
set +e
/usr/bin/xcodebuild test \
    -project "$config_dir/project/AgentOrchestrationGUITests.xcodeproj" \
    -scheme AgentOrchestrationGUITests \
    -destination 'platform=macOS' \
    -derivedDataPath "$config_dir/project/DerivedData" \
    -resultBundlePath "$result_bundle" \
    CODE_SIGNING_ALLOWED=YES \
    > >(tee "$artifacts/xcodebuild.log") 2>&1
test_status=$?
set -e

# The synthetic main owns its helper credential; ask it to stop its children
# through the real helper, then ask the Host to stop only when idle.
: > "$state/stop"
for _ in $(seq 1 80); do
    if ! /usr/bin/pgrep -f "$bin/claude" >/dev/null 2>&1; then break; fi
    sleep 0.25
done
if [ -x "$app/Contents/Helpers/MuxHavenHostRuntime.app/Contents/MacOS/muxhaven-host" ]; then
    "$app/Contents/Helpers/MuxHavenHostRuntime.app/Contents/MacOS/muxhaven-host" \
        --namespace org.muxhaven.local.app.development --stop-if-idle \
        > "$artifacts/stop-host.log" 2>&1 || true
fi

if [ "$test_status" != 0 ]; then
    printf 'XCUITest failed; see %s\n' "$result_bundle" >&2
    exit "$test_status"
fi
printf 'PASS: agent orchestration GUI interaction\n'
