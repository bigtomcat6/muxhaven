#!/bin/bash
# Host-side entry point for the repeatable agent-orchestration GUI check.
#
# The packaged app, a synthetic Claude/OpenCode pair and XCUITest all run in a
# disposable Tart guest. This script never opens the app on the live desktop.
set -euo pipefail
umask 077

repo=$(cd -P "$(dirname "$0")/../.." && pwd -P)
client="$HOME/.agents/skills/tart-macos-ci/scripts/tart_ci.py"
mode=run
timeout=3600
app_path=
includes=()
output=

usage() {
    cat >&2 <<'EOF'
Usage: scripts/app/test-agent-orchestration-gui.sh [options]

  --preflight        Inspect source and an existing packaged app; do not build or run.
  --prepare          Build/verify the app and fixture, but do not run the UI test.
  --app PATH         Use this packaged app inside the repository. It is included in
                     the Tart source snapshot without changing the app.
  --include PATH     Include one explicit offline input inside the repository
                     (for example a prepared .build/checkouts/SwiftTerm).
  --timeout SECONDS  Tart job timeout (default 3600).
  --output PATH      Tart result directory. Default is under
                     ~/.local/state/muxhaven-agent-orchestration/gui-runs/.
EOF
    exit 2
}

while (($#)); do
    case "$1" in
        --preflight) mode=inspect; shift ;;
        --prepare) mode=prepare; shift ;;
        --app) app_path=${2:?missing --app value}; shift 2 ;;
        --include) includes+=("${2:?missing --include value}"); shift 2 ;;
        --timeout) timeout=${2:?missing --timeout value}; shift 2 ;;
        --output) output=${2:?missing --output value}; shift 2 ;;
        -h|--help) usage ;;
        *) printf 'Unknown option: %s\n' "$1" >&2; usage ;;
    esac
done
[[ "$timeout" =~ ^[1-9][0-9]*$ ]] || { printf 'Invalid timeout: %s\n' "$timeout" >&2; exit 2; }
test -f "$client" && test -x /usr/bin/python3 || {
    printf 'BLOCKED: the tart-macos-ci client is unavailable: %s\n' "$client" >&2
    exit 77
}

app_relative=
if [ -n "$app_path" ]; then
    test -e "$app_path" || { printf 'Missing app: %s\n' "$app_path" >&2; exit 1; }
    app_absolute=$(cd -P "$(dirname "$app_path")" && pwd -P)/$(basename "$app_path")
    case "$app_absolute/" in
        "$repo"/*) app_relative=${app_absolute#"$repo"/} ;;
        *) printf 'BLOCKED: --app must be inside the repository so Tart can include it: %s\n' "$app_absolute" >&2; exit 77 ;;
    esac
    includes+=("$app_relative")
fi

# When no app is supplied and the independent offline lane prepared the pinned
# public SwiftPM closure, include exactly that input so the guest can resolve
# without network. The source tree is otherwise unchanged.
offline_input=.build/orchestration-tart-input
if [ -z "$app_relative" ] && [ "$mode" != inspect ] && [ -d "$repo/$offline_input" ]; then
    case " ${includes[*]-} " in
        *" $offline_input "*) ;;
        *) includes+=("$offline_input"); printf 'Using prepared offline SwiftPM input: %s\n' "$offline_input" ;;
    esac
fi

state_root="$HOME/.local/state/muxhaven-agent-orchestration"
mkdir -p "$state_root"
if [ -z "$output" ]; then
    output="$state_root/gui-runs/$(date -u +%Y%m%dT%H%M%SZ)-$$"
fi
case "$output/" in
    "$repo"/*) printf 'BLOCKED: keep Tart results outside the source tree: %s\n' "$output" >&2; exit 77 ;;
esac

printf 'Tart doctor:\n'
if ! /usr/bin/python3 "$client" doctor; then
    printf 'BLOCKED: the disposable Tart environment is unavailable or incompatible.\n' >&2
    exit 77
fi
printf '\nResult directory: %s\n' "$output"

include_arguments=()
if ((${#includes[@]})); then
    for include in "${includes[@]}"; do
        include_arguments+=(--include "$include")
    done
fi

guest_command=(/bin/zsh -lc
    'exec "$TART_CI_SOURCE_DIR/scripts/app/agent-orchestration-gui/guest-run.sh" "$@"'
    muxhaven-gui --mode "$mode")
if [ -n "$app_relative" ]; then
    guest_command+=(--app "$app_relative")
fi

printf 'Submitting to Tart. Guest command:\n'
printf '  %q' "${guest_command[@]}"
printf '\n'
set +e
if ((${#include_arguments[@]})); then
    /usr/bin/python3 "$client" run \
        --source "$repo" \
        --timeout "$timeout" \
        --output "$output" \
        "${include_arguments[@]}" \
        -- "${guest_command[@]}"
else
    /usr/bin/python3 "$client" run \
        --source "$repo" \
        --timeout "$timeout" \
        --output "$output" \
        -- "${guest_command[@]}"
fi
status=$?
set -e

# tart_ci.py reports any nonzero guest command as 1. Preserve the guest's
# documented blocked code so a missing integration prerequisite is not
# mistaken for a real GUI failure.
if [ "$status" = 1 ] && [ -f "$output/guest/guest-result.json" ]; then
    guest_exit=$(/usr/bin/python3 - "$output/guest/guest-result.json" <<'PY'
import json
import sys
try:
    with open(sys.argv[1], encoding="utf-8") as source:
        print(int(json.load(source).get("exit_code", 1)))
except (OSError, ValueError, TypeError):
    print(1)
PY
)
    if [ "$guest_exit" = 77 ]; then
        status=77
    fi
fi

case "$status" in
    0) printf 'PASS: Tart GUI acceptance completed. Inspect %s/guest/.\n' "$output" ;;
    1) printf 'FAIL: the GUI acceptance or a build step failed. Inspect %s.\n' "$output" >&2 ;;
    75) printf 'UNCERTAIN: Tart transport or artifacts need reconciliation. Inspect %s/status.json before rerunning.\n' "$output" >&2 ;;
    77) printf 'BLOCKED: prerequisite or guest integration is unavailable. Inspect %s.\n' "$output" >&2 ;;
    124) printf 'TIMEOUT: the Tart job did not finish within %ss. Treat it as incomplete.\n' "$timeout" >&2 ;;
    130) printf 'CANCELLED: the Tart job was cancelled; artifacts may be incomplete.\n' >&2 ;;
    *) printf 'Tart job exited with status %s. Inspect %s.\n' "$status" "$output" >&2 ;;
esac
exit "$status"
