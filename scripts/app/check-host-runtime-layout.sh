#!/bin/bash
set -euo pipefail
# Disposable feasibility gate for the Host service layout: two GUI-less signed
# test bundles register themselves, keep independent identities, survive removal
# of a desktop wrapper, and unregister selectively. It never touches an installed
# app, the personal Host or any identifier outside the test namespace.
#
# The file can be sourced by scripts/app/test-host-runtime-layout.py, which drives
# the helpers below with fakes. Sourcing only defines functions and overridable
# defaults: it does not touch PATH, umask or any external command, so the offline
# test can keep a fake-only environment. `main` narrows PATH and umask itself.

usage() { printf 'Usage: %s --root <private-disposable-directory> --signing-identity <existing-identity> --layout legacy|versioned|production-layout [--inspect-login-items]\n' "$0" >&2; printf '       %s --layout production-candidate --candidate <signed support app>\n' "$0" >&2; printf '  production-layout proves the immutable support-app relocation/reuse path with a generated test namespace; it never registers a production identifier.\n' "$0" >&2; printf '  production-candidate statically validates a signed release support app: manifest, namespace, build-qualified identity, agent layout and signature. It performs no registration, status or unregister call.\n' "$0" >&2; printf '  --inspect-login-items is accepted only with --layout versioned and requires an interactive foreground controlling terminal.\n' "$0" >&2; exit 2; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
fail_signing() { printf 'SIGNING FAIL: %s\n' "$*" >&2; printf 'artifacts-preserved=%s\n' "${root:-unknown}" >&2; exit 20; }
note() { printf '%s\n' "$*"; }

test_namespace=org.muxhaven.test.hostlayout
fixture_name=hostlayout-fixture
production_published=

# UI inspection is a separate, user-operated branch. The physical app basename,
# CFBundleName and CFBundleDisplayName stay controlled here; the normal gates keep
# their existing A.app/B.app metadata. The human observation budget is bounded both
# by a total cap and by the fixture's own 120-second marker lifetime.
inspect_login_items=0
a_basename=A.app
b_basename=B.app
a_ui_name=
b_ui_name=
fixture_lifetime=120
fixture_cleanup_margin=20
observation_limit=60
inspection_attestation=both-rows-unambiguous

# Tool locations are overridable defaults for every sensitive external binary. The
# harness never reaches one by bare name, so the offline test can replace each with
# a fail-fast fake and keep its PATH fake-only. Harmless text utilities stay bare.
python_bin=${python_bin:-/usr/bin/python3}
codesign_bin=${codesign_bin:-/usr/bin/codesign}
plutil_bin=${plutil_bin:-/usr/bin/plutil}
launchctl_bin=${launchctl_bin:-/bin/launchctl}
sfltool_bin=${sfltool_bin:-/usr/bin/sfltool}
pgrep_bin=${pgrep_bin:-/usr/bin/pgrep}
ps_bin=${ps_bin:-/bin/ps}
security_bin=${security_bin:-/usr/bin/security}
xcrun_bin=${xcrun_bin:-/usr/bin/xcrun}

# ---- Bounded direct-child execution. Never retries, never answers prompts. ----
# Exit 124 identifies a deadline, 127 a failed start, 128+signal an operator
# cancellation, otherwise the child status. The child runs in its own session, so
# a terminal interrupt never reaches it directly: this helper must terminate and
# reap that owned process group itself on cancellation as well as on a deadline,
# or an interrupted signing/control call would outlive its caller.
run_bounded() { # seconds label command...
    local seconds=$1 label=$2 bounded_pid= cancel= status=0 saved_traps
    shift 2
    saved_traps=$(trap -p INT TERM)
    # Forward an operator interrupt to the helper, which owns the child group.
    trap 'cancel=TERM; test -z "$bounded_pid" || kill -TERM "$bounded_pid" 2>/dev/null || true' TERM
    trap 'cancel=INT; test -z "$bounded_pid" || kill -INT "$bounded_pid" 2>/dev/null || true' INT
    "$python_bin" - "$seconds" "$label" "$@" <<'PY' &
import os, signal, subprocess, sys

timeout, label, command = float(sys.argv[1]), sys.argv[2], sys.argv[3:]

class Cancelled(Exception):
    def __init__(self, signum):
        self.signum = signum

def cancel(signum, _frame):
    raise Cancelled(signum)

for number in (signal.SIGINT, signal.SIGTERM):
    signal.signal(number, cancel)

def reap_group(child):
    # Ignore a second interrupt while the owned group is being torn down.
    for number in (signal.SIGINT, signal.SIGTERM):
        signal.signal(number, signal.SIG_IGN)
    try:
        os.killpg(child.pid, signal.SIGKILL)
    except OSError:
        # The group is already gone or no longer signalable; wait() still reaps.
        pass
    child.wait()

child = None
try:
    try:
        child = subprocess.Popen(command, start_new_session=True)
    except OSError as error:
        print(f"bounded-start-failed={label} error={error.__class__.__name__}", file=sys.stderr)
        sys.exit(127)
    status = child.wait(timeout=timeout)
except subprocess.TimeoutExpired:
    reap_group(child)
    print(f"bounded-timeout={label}", file=sys.stderr)
    sys.exit(124)
except Cancelled as cancellation:
    if child is not None:
        reap_group(child)
    print(f"bounded-cancelled={label} signal={cancellation.signum}", file=sys.stderr)
    sys.exit(128 + cancellation.signum)
sys.exit(status if status >= 0 else 128 - status)
PY
    bounded_pid=$!
    if test -n "$cancel"; then
        kill -s "$cancel" "$bounded_pid" 2>/dev/null || true
    fi
    while :; do
        # wait returns early when a trap runs; keep waiting until the helper exits.
        wait "$bounded_pid" || status=$?
        if test -z "$cancel"; then
            break
        fi
        kill -0 "$bounded_pid" 2>/dev/null || break
        status=0
    done
    eval "$saved_traps"
    if test -n "$cancel"; then
        # Re-deliver the interruption now that the owned group is gone, so the
        # driver's handler (and its cleanup) decides how the whole run ends. `$$`
        # is the driver shell even when this helper runs inside a substitution.
        kill -s "$cancel" "$$" 2>/dev/null || true
    fi
    return "$status"
}

# ---- Interruptible output capture for the driver. A plain `out=$(control ...)`
# defers the driver's signal trap until the substitution returns, so operator
# cancellation would leave the owned command running until its deadline. Run the
# bounded command as an owned background job writing to a private file and wait
# where the trap can run. Only pass a command that runs run_bounded directly in
# this subshell (control or run_bounded); a nested command substitution would not
# receive the forwarded signal. The driver calls this sequentially, so one private
# capture file is enough.
capture_file=
capture() { # variable-name command...
    local name=$1 capture_pid= status=0 saved_traps cancel= contents
    shift
    if test -z "$capture_file"; then
        capture_file="${root:-${TMPDIR:-/tmp}}/.muxhaven-capture.$$"
        (umask 077 && : > "$capture_file") || return 1
    fi
    saved_traps=$(trap -p INT TERM)
    trap 'cancel=TERM; test -z "$capture_pid" || kill -TERM "$capture_pid" 2>/dev/null || true' TERM
    trap 'cancel=INT; test -z "$capture_pid" || kill -INT "$capture_pid" 2>/dev/null || true' INT
    "$@" > "$capture_file" &
    capture_pid=$!
    if test -n "$cancel"; then
        kill -s "$cancel" "$capture_pid" 2>/dev/null || true
    fi
    while :; do
        wait "$capture_pid" || status=$?
        if test -z "$cancel"; then
            break
        fi
        kill -0 "$capture_pid" 2>/dev/null || break
        status=0
    done
    eval "$saved_traps"
    contents=$(cat "$capture_file")
    printf -v "$name" '%s' "$contents"
    if test -n "$cancel"; then
        # The owned bounded command already re-delivered to `$$`; this covers a
        # signal that arrived before that command installed its own trap.
        kill -s "$cancel" "$$" 2>/dev/null || true
    fi
    return "$status"
}

# ---- Service inventories. Unknown state is an error, never apparent absence.
# Every parser below requires the recognised inventory structure first: a
# successful command with empty or unfamiliar output is reported as unknown, not
# as "no services". Identifiers are compared literally, never as substrings, so
# `...hostlayoutX` cannot stand in for `...hostlayout`.

# True when the identifier is the namespace itself or a dotted child of it.
identifier_in_namespace() { # namespace, identifier
    awk -v namespace="$1" -v identifier="$2" 'BEGIN {
        exit !(identifier == namespace || index(identifier, namespace ".") == 1)
    }'
}

# True when any non-empty line is an exact namespace member.
stream_in_namespace() { # namespace, stream on stdin
    local namespace=$1 line found=1
    # Consume the whole stream even after a match. Returning early would kill the
    # upstream producer with SIGPIPE; under `pipefail` that becomes a false
    # failure instead of the membership result.
    while IFS= read -r line; do
        test -n "$line" || continue
        if identifier_in_namespace "$namespace" "$line"; then
            found=0
        fi
    done
    return "$found"
}

launchd_services() { # service labels of the gui domain, exit 1 when unrecognised
    local output rc=0
    output=$(run_bounded 15 launchctl-services "$launchctl_bin" print "gui/$EUID") || return 1
    # Shape: a tab-indented "services = {" header, one entry per line whose final
    # field is the job label, and a closing "}" at the same indentation. A missing
    # header/footer, an empty section or a line without a label is not evidence of
    # absence. Drain the text after the footer: exiting early would kill the
    # upstream producer with SIGPIPE, which `pipefail` reports as a failure.
    printf '%s\n' "$output" | awk '
        $0 == "\tservices = {" && !closed { inside = 1; next }
        inside && $0 == "\t}" { closed = 1; inside = 0; next }
        inside {
            entries++
            count = split($0, fields, /[[:space:]]+/)
            label = fields[count]
            if (label == "") { invalid = 1; next }
            print label
        }
        END { if (!closed || entries == 0 || invalid) exit 1 }' || rc=$?
    return "$rc"
}

btm_dump() { # raw service-record inventory, exit 1 when the structure is unrecognised
    local output
    output=$(run_bounded 30 sfltool-dumpbtm "$sfltool_bin" dumpbtm) || return 1
    # Native macOS 26 `sfltool dumpbtm` has one section per UID. Its header is
    # ` Records for UID <uid> : <UUID>` (leading space, spaces around the colon,
    # a UUID instead of the count older fictitious fixtures used) and its items
    # are ` #n:` blocks under one ` Items:` marker. Empty output, a missing or
    # changed header, a missing Items: marker, non-sequential item numbers, an
    # own section with no item blocks or a malformed record field is an unknown
    # inventory, never an empty one. A future shape must be learned from a fresh
    # observation rather than inferred here; unrecognised shapes fail closed.
    # The header declares no total, so a structurally valid prefix cut exactly at
    # an item boundary can be accepted and omit later records; this check cannot
    # prove that the whole capture is present.
    printf '%s\n' "$output" | btm_identifiers >/dev/null || return 1
    printf '%s\n' "$output"
}

# Identifier values from the current user's native section. Other UIDs are
# structurally checked but their identifiers are not this harness's ownership
# evidence and may use opaque values (`Unknown Developer`, spaces, no numeric
# prefix). The fixture namespace is matched literally downstream; an unrelated
# opaque identifier never invalidates an otherwise valid inventory. In the
# current user's section every item must carry exactly one non-empty Identifier
# and at most one non-empty Parent Identifier, with no duplicate identifiers, and
# the section must contain at least one item; an own section with Items: and zero
# item blocks is unobserved and remains unknown rather than reading as a count of
# zero. Those checks fail closed on malformed records, but they cannot prove
# completeness: the native header has no declared total, so a capture cut exactly
# at a complete item boundary is accepted as a shorter section and can omit later
# records. Independent command and lifecycle evidence is still required.
btm_identifiers() {
    awk -v own_uid="$EUID" '
        function finish_record() {
            if (!in_record) return
            if (section_uid + 0 == own_uid + 0) {
                if (identifier_count != 1 || identifier_value == "") bad = 1
                if (parent_count > 1 || (parent_count == 1 && parent_value == "")) bad = 1
                if (identifier_count == 1) {
                    if (identifier_seen[identifier_value]++) bad = 1
                }
            }
            in_record = 0
            identifier_count = 0
            identifier_value = ""
            parent_count = 0
            parent_value = ""
        }
        function finish_section() {
            if (!in_section) return
            finish_record()
            if (!items_seen) bad = 1
            if (section_uid + 0 == own_uid + 0 && section_items == 0) bad = 1
            if (section_seen[section_uid]++) bad = 1
            in_section = 0
            items_seen = 0
            section_items = 0
            section_uid = ""
            expected_number = 1
        }
        /^[[:space:]]*Records for / {
            finish_section()
            if ($0 !~ /^[[:space:]]*Records for UID -?[0-9]+[[:space:]]*:[[:space:]]*[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}[[:space:]]*$/) {
                bad = 1
                next
            }
            value = $0
            sub(/^[[:space:]]*Records for UID /, "", value)
            sub(/[[:space:]]*:.*$/, "", value)
            section_uid = value + 0
            in_section = 1
            sections++
            if (section_uid + 0 == own_uid + 0) own_sections++
            section_items = 0
            expected_number = 1
            next
        }
        /^[[:space:]]*Items:[[:space:]]*$/ {
            if (!in_section || items_seen) { bad = 1; next }
            items_seen = 1
            next
        }
        /^[[:space:]]*#[0-9]+:[[:space:]]*$/ {
            if (!in_section || !items_seen) { bad = 1; next }
            finish_record()
            value = $0
            sub(/^[[:space:]]*#/, "", value)
            sub(/:.*$/, "", value)
            if ((value + 0) != expected_number) bad = 1
            expected_number++
            section_items++
            in_record = 1
            next
        }
        /^[[:space:]]*Parent Identifier:[[:space:]]*/ {
            if (!in_record || !in_section) { bad = 1; next }
            if (section_uid + 0 == own_uid + 0) {
                value = $0
                sub(/^[[:space:]]*Parent Identifier:[[:space:]]*/, "", value)
                parent_count++
                parent_value = value
                if (value == "") bad = 1
            }
            next
        }
        /^[[:space:]]*Identifier:[[:space:]]*/ {
            if (!in_record || !in_section) { bad = 1; next }
            if (section_uid + 0 == own_uid + 0) {
                value = $0
                sub(/^[[:space:]]*Identifier:[[:space:]]*/, "", value)
                identifier_count++
                identifier_value = value
                if (value == "") bad = 1
                if (identifier_count == 1) print value
            }
            next
        }
        END {
            finish_section()
            if (!sections || own_sections != 1) bad = 1
            if (bad) exit 3
        }'
}

btm_in_namespace() { # namespace, recognised dump -> 0 member, 1 no member, 2 unknown
    local identifiers found
    identifiers=$(printf '%s\n' "$2" | btm_identifiers) || return 2
    found=$(printf '%s\n' "$identifiers" | awk -v namespace="$1" '{
        value = $0
        sub(/^[0-9]+\./, "", value)
        if (!found && (value == namespace || index(value, namespace ".") == 1)) found = 1
    } END { print found ? "yes" : "no" }') || return 2
    test "$found" = yes && return 0
    return 1
}

# A service-record snapshot is one inventory observation. The driver takes one per
# logical phase and passes that validated text to every count/record reader in the
# same phase; it never carries one across registration, unregister, reuse or
# cleanup effects. A refused or malformed inventory is sticky, so the EXIT cleanup
# cannot quietly retry a sensitive call that may prompt for authentication.
# Snapshot/count helpers write through a caller variable so the flag reaches the
# driver instead of being lost inside a command substitution.
record_inventory_failed=0
take_record_snapshot() { # variable-name -> validated inventory, exit 1 when unknown
    local name=$1 dump
    printf -v "$name" ''
    # Validate every record's Identifier here, in the caller's shell, so later
    # readers of this snapshot cannot turn a malformed observation into absence.
    if dump=$(btm_dump) && printf '%s\n' "$dump" | btm_identifiers >/dev/null; then
        printf -v "$name" '%s' "$dump"
        return 0
    fi
    record_inventory_failed=1
    return 1
}

record_count_in_snapshot() { # label, validated inventory -> count on stdout
    local identifiers count
    # Re-validate so a malformed snapshot can never read as zero records.
    identifiers=$(printf '%s\n' "$2" | btm_identifiers) || return 1
    count=$(printf '%s\n' "$identifiers" | awk -v want="8.$1" '$0 == want { n++ } END { print n + 0 }')
    printf '%s\n' "$count"
}

# One-observation count for a standalone check. The phase driver deliberately
# does not use this: it observes once per phase and counts every needed label from
# that snapshot, so a second sensitive inventory is never issued.
service_record_count() { # label -> one fresh observation, count on stdout
    local snapshot
    take_record_snapshot snapshot || { printf 'unknown\n'; return 1; }
    record_count_in_snapshot "$1" "$snapshot"
}

launch_agents_matches() { # namespace -> matching file count, exit 1 when unknown
    local directory="$HOME/Library/LaunchAgents" listing count=0 name
    test -d "$directory" || { printf '0\n'; return 0; }
    listing=$(ls "$directory") || return 1
    while IFS= read -r name; do
        test -n "$name" || continue
        identifier_in_namespace "$1" "$name" && count=$((count + 1))
    done <<< "$listing"
    printf '%s\n' "$count"
}

# One preflight observation for the generated namespace. Only this run's exact
# logical namespace participates; a service, service record or LaunchAgents file
# in any other namespace is unrelated and must not block or be touched.
namespace_collision() { # namespace, validated inventory -> kind; 0 collision, 1 none, 2 unknown
    local namespace=$1 records=$2 services listing state=0
    services=$(launchd_services) || return 2
    if printf '%s\n' "$services" | stream_in_namespace "$namespace"; then
        printf 'service\n'
        return 0
    fi
    btm_in_namespace "$namespace" "$records" || state=$?
    case "$state" in
        0) printf 'service-record\n'; return 0 ;;
        1) ;;
        *) return 2 ;;
    esac
    listing=$(launch_agents_matches "$namespace") || return 2
    test "$listing" = 0 && return 1
    printf 'launchagents\n'
    return 0
}

btm_agent_block_in_snapshot() { # label, validated inventory -> one native record block
    # Validate every block before extracting one; a malformed record is an unknown
    # inventory, not a missing background item. A valid capture cut at a complete
    # item boundary can still omit the later block, so an empty result is only as
    # trustworthy as the inventory capture itself.
    printf '%s\n' "$2" | btm_identifiers >/dev/null || return 1
    printf '%s\n' "$2" | awk -v want="Identifier: 8.$1" -v own_uid="$EUID" '
        function emit() {
            if (!emitted) printf "%s", block
            emitted = 1
            in_record = 0
            found = 0
        }
        /^[[:space:]]*Records for UID / {
            if (in_record) {
                if (found) emit()
                in_record = 0
            }
            value = $0
            sub(/^[[:space:]]*Records for UID /, "", value)
            sub(/[[:space:]]*:.*$/, "", value)
            section_uid = value + 0
            next
        }
        /^[[:space:]]*#[0-9]+:[[:space:]]*$/ {
            if (in_record) {
                if (found) emit()
                in_record = 0
            }
            in_record = 1
            block = $0 ORS
            next
        }
        in_record {
            block = block $0 ORS
            line = $0
            sub(/^[[:space:]]+/, "", line)
            if (section_uid + 0 == own_uid + 0 && line == want) found = 1
        }
        END {
            if (in_record && found && !emitted) printf "%s", block
        }'
}

# A registered owner's current Login Items record must carry exactly this run's
# label, agent type, bundle parent and a controlled declared-plist URL. This is the
# backend half of the UI handoff; enabled/disabled disposition is not inferred from
# the UI, and cleanup assesses disposition separately.
registered_record_holds() { # side, validated snapshot
    local side=$1 snapshot=$2 label bundle count block value
    label=$(label_for "$side")
    bundle=$(bundle_for "$side")
    test -n "$label" && test -n "$bundle" || return 1
    count=$(record_count_in_snapshot "$label" "$snapshot") || return 1
    test "$count" = 1 || return 1
    block=$(btm_agent_block_in_snapshot "$label" "$snapshot") || return 1
    test -n "$block" || return 1
    value=$(record_field "$block" Identifier) || return 1
    test "$value" = "8.$label" || return 1
    value=$(record_field "$block" Type) || return 1
    test "$value" = 'agent (0x8)' || return 1
    value=$(record_field "$block" 'Parent Identifier') || return 1
    test "$value" = "2.$bundle" || return 1
    value=$(record_field "$block" URL) || return 1
    record_url_known "$side" "$value"
}

# ---- Owned fixture process inventory. The regular fixture service argv this
# harness generates is `hostlayout-fixture serve --plist-name <label>.plist
# --marker <root>/state/{a,b}.json`. The production-layout support agent instead
# runs its exact published Host as
# `<published>/Contents/MacOS/muxhaven-host --namespace <this-run-namespace>`;
# only that exact shape counts as owned in that layout. Reviewing foreign
# processes is fail-closed and this harness never signals a process it did not
# start.
fixture_argv_owned() { # run-scope(all|this-run), command line
    local scope=$1 command=$2
    local -a argv
    local index executable=0 serving=0 marker= plist=
    read -r -a argv <<< "$command"
    test "${#argv[@]}" -ge 2 || return 1
    if test "${layout:-}" = production-layout; then
        test "${#argv[@]}" -eq 3 || return 1
        test -n "${production_published:-}" && test -n "${namespace:-}" || return 1
        test "${argv[0]}" = "$production_published/Contents/MacOS/muxhaven-host" || return 1
        test "${argv[1]}" = --namespace || return 1
        test "${argv[2]}" = "$namespace" || return 1
        case "$scope" in
            this-run|side:a) return 0 ;;
            *) return 1 ;;
        esac
    fi
    case "${argv[0]}" in */hostlayout-fixture|hostlayout-fixture|*/muxhaven-host|muxhaven-host) executable=1 ;; esac
    test "$executable" = 1 || return 1
    for (( index = 1; index < ${#argv[@]}; index++ )); do
        case "${argv[index]}" in
            serve) serving=1 ;;
            --marker)
                index=$((index + 1))
                test "$index" -lt "${#argv[@]}" || return 1
                marker=${argv[index]} ;;
            --plist-name)
                index=$((index + 1))
                test "$index" -lt "${#argv[@]}" || return 1
                plist=${argv[index]} ;;
        esac
    done
    test "$serving" = 1 || return 1
    case "$scope" in
        all) test -n "$plist" ;;
        this-run)
            case "$marker" in "$root/state/a.json"|"$root/state/b.json") ;; *) return 1 ;; esac
            test "$plist" = "${a_plist:-}" || test "$plist" = "${b_plist:-}"
            ;;
        side:a)
            test "$marker" = "$root/state/a.json" || return 1
            test "$plist" = "${a_plist:-}"
            ;;
        side:b)
            test "$marker" = "$root/state/b.json" || return 1
            test "$plist" = "${b_plist:-}"
            ;;
        *) return 1 ;;
    esac
}

fixture_processes() { # pattern [this-run] -> owned fixture pids, exit 1 when unknown
    local pattern=$1 scope=${2:-all} candidates pid command rc=0
    candidates=$(run_bounded 15 fixture-process-inventory "$pgrep_bin" -f "$pattern") || rc=$?
    case "$rc" in
        0) ;;
        1) return 0 ;;
        *) return 1 ;;
    esac
    for pid in $candidates; do
        # A failed inspection is unknown, not an absent fixture: skipping it would
        # turn an unreadable candidate into apparent absence. The process is never
        # signalled or adopted here.
        command=$("$ps_bin" -o command= -p "$pid") || return 1
        fixture_argv_owned "$scope" "$command" && printf '%s\n' "$pid"
    done
    return 0
}

# `process_state` reports present/absent and is unknown when pgrep itself fails.
process_state() { # pattern [this-run]
    local owned
    owned=$(fixture_processes "$@") || { printf 'unknown\n'; return 1; }
    test -n "$owned" && printf 'present\n' || printf 'absent\n'
}

# ---- Assertion accounting. Singleton-isolation failures are counted separately
# so the legacy negative control cannot pass on an unrelated failure. ----
assertions_failed=0
isolation_failures=0
isolation_failed_keys=
# The singleton layout collapses exactly these observations. Sharing the logical
# namespace is a precondition both layouts satisfy, so it is not an isolation
# failure; setup, cleanup and unrelated assertions are checked by their callers.
isolation_expected_keys='labels host-ids registrations b-instance b-heartbeat'

expect() { # description, actual, expected
    if test "$2" = "$3"; then
        note "ASSERT PASS: $1"
    else
        note "ASSERT FAIL: $1 (expected '$3', actual '$2')"
        assertions_failed=$((assertions_failed + 1))
    fi
}

expect_isolation() { # key, description, actual, expected
    if test "$3" = "$4"; then
        note "ASSERT PASS: $2"
    else
        note "ASSERT FAIL (isolation:$1): $2 (expected '$4', actual '$3')"
        assertions_failed=$((assertions_failed + 1))
        isolation_failures=$((isolation_failures + 1))
        isolation_failed_keys="${isolation_failed_keys:+$isolation_failed_keys }$1"
    fi
}

expect_advance() { # description, before, after
    if test "$2" -lt "$3" 2>/dev/null; then
        note "ASSERT PASS: $1"
    else
        note "ASSERT FAIL: $1 (before '$2', after '$3')"
        assertions_failed=$((assertions_failed + 1))
    fi
}

evaluate_control() {
    case "$layout" in
        versioned|production-layout)
            test "$assertions_failed" -eq 0 && test "$isolation_failures" -eq 0
            ;;
        legacy)
            # Exactly the singleton-isolation assertions must fail; setup, cleanup
            # and unrelated assertions are checked separately by their callers.
            test "$isolation_failed_keys" = "$isolation_expected_keys" \
                && test "$assertions_failed" -eq "$isolation_failures"
            ;;
        *) return 1 ;;
    esac
}

# ---- Fixture identity and cleanup bookkeeping. Registration attempts are tracked
# before the call so pending approval or a failed start is still unregistered. ----
a_registration_attempted=0
b_registration_attempted=0
cleanup_failed=0
# A final post-cleanup record snapshot and whether it is still valid. Any real
# unregister state change invalidates it, so the EXIT cleanup cannot claim that a
# pre-cleanup inventory proves current absence.
cleanup_records=
cleanup_records_valid=0
cleanup_verified=0
history_retained=0
a_unregister_output=
b_unregister_output=
a_register_output=
b_register_output=
evidence=
observation_deadline=0
cleanup_record_state_result=
cleanup_record_state_reason=

executable_for() { # a|b, resolving both known locations after a relocation
    local desktop_exe preserved_exe
    if test "${layout:-}" = production-layout; then
        case "$1" in
            a) printf '%s\n' "${production_published:-}/Contents/MacOS/muxhaven-host" ;;
            b) return 1 ;;
            *) return 1 ;;
        esac
        return 0
    fi
    case "$1" in
        a) desktop_exe="${desktop:-}/Contents/Runtimes/${a_basename:-A.app}/Contents/MacOS/hostlayout-fixture"; preserved_exe="${preserved:-}/${a_basename:-A.app}/Contents/MacOS/hostlayout-fixture" ;;
        b) desktop_exe="${desktop:-}/Contents/Runtimes/${b_basename:-B.app}/Contents/MacOS/hostlayout-fixture"; preserved_exe="${preserved:-}/${b_basename:-B.app}/Contents/MacOS/hostlayout-fixture" ;;
        *) return 1 ;;
    esac
    if test -x "$preserved_exe"; then printf '%s\n' "$preserved_exe"
    else printf '%s\n' "$desktop_exe"
    fi
}

plist_for() { case "$1" in a) printf '%s\n' "$a_plist" ;; b) printf '%s\n' "$b_plist" ;; esac; }
label_for() { case "$1" in a) printf '%s\n' "$a_label" ;; b) printf '%s\n' "$b_label" ;; esac; }
bundle_for() { case "$1" in a) printf '%s\n' "$a_bundle" ;; b) printf '%s\n' "$b_bundle" ;; esac; }
host_id_for() { case "$1" in a) printf '%s\n' "${a_host_id:-}" ;; b) printf '%s\n' "${b_host_id:-}" ;; esac; }
owner_attempted() { case "$1" in a) test "$a_registration_attempted" = 1 ;; b) test "$b_registration_attempted" = 1 ;; *) return 1 ;; esac; }

# Private per-run evidence. Only inspect mode writes these files; normal gates are
# unchanged. Each direct child invocation keeps its own output and exit status so a
# later capture cannot overwrite the evidence for an earlier owner or phase.
write_private_file() { # path, contents
    local path=$1 contents=$2
    (umask 077 && printf '%s\n' "$contents" > "$path" && chmod 600 "$path")
}

record_owner_evidence() { # side, phase, exit-status, output
    test "${inspect_login_items:-0}" = 1 || return 0
    local side=$1 phase=$2 status=$3 output=$4
    test -n "${evidence:-}" || return 1
    write_private_file "$evidence/$side-$phase.txt" "$(printf 'exit=%s\n%s' "$status" "$output")"
}

namespace_relation() {
    local bundle shared=0
    for bundle in "$a_bundle" "$b_bundle"; do
        case "$bundle" in
            "$namespace"|"$namespace".*) shared=$((shared + 1)) ;;
        esac
    done
    test "$shared" -eq 2 && printf 'shared\n' || printf 'foreign\n'
}

unregister_attempt() { # a|b, independent of whether a launchd job is visible
    local side=$1 attempted executable plist label out result status_after rc evidence_failed=0
    case "$side" in
        a) attempted=$a_registration_attempted ;;
        b) attempted=$b_registration_attempted ;;
        *) return 1 ;;
    esac
    test "$attempted" = 1 || return 0
    # The legacy singleton has one shared key. Assess it once through the owner
    # that actually registered it (A, the first attempted side) rather than
    # invoking the same unregister twice.
    if test "${layout:-}" = legacy && test "$a_registration_attempted" = 1 \
        && test "$side" = b \
        && test "$a_label" = "$b_label" && test "$a_plist" = "$b_plist"; then
        return 0
    fi
    executable=$(executable_for "$side"); plist=$(plist_for "$side"); label=$(label_for "$side")
    printf -v "${side}_unregister_output" '%s' ''
    if test ! -x "$executable"; then
        note "CLEANUP UNKNOWN: no executable resolves for $label"
        cleanup_records_valid=0
        cleanup_records=
        return 1
    fi
    rc=0
    capture out run_bounded 60 "unregister-$side" "$executable" unregister --plist-name "$plist" || rc=$?
    printf -v "${side}_unregister_output" '%s' "$out"
    if ! record_owner_evidence "$side" unregister "$rc" "$out"; then
        note "CLEANUP EVIDENCE FAILED: $label unregister output was not recorded"
        evidence_failed=1
    fi
    result=$(field_once "$out" result) || result=
    status_after=$(field_once "$out" status-after) || status_after=
    # A successful mutation is acknowledged only by an explicit final
    # not-registered status. not-found and missing/duplicate fields are unknown.
    if test "$rc" -eq 0 && test "$status_after" = not-registered \
        && { test "$result" = unregistered || test "$result" = already-unregistered; }; then
        if test "$result" = unregistered; then
            # A real state change invalidates any snapshot taken earlier. The
            # caller's final observation must be re-taken, not reused.
            cleanup_records_valid=0
            cleanup_records=
        fi
        test "$evidence_failed" -eq 0
        return $?
    fi
    # An unverified unregister may have changed state, so no earlier snapshot can
    # describe the current inventory. Invalidating it permits at most the single
    # post-cleanup observation, never reuse of a pre-cleanup snapshot.
    printf -v "${side}_unregister_output" '%s' ''
    cleanup_records_valid=0
    cleanup_records=
    note "CLEANUP UNKNOWN: $label unregister result='$result' status-after='$status_after' exit=$rc"
    printf '%s\n' "$out" | sed 's/^/  cleanup: /'
    return 1
}

cleanup_fixtures() {
    local status=$?
    trap - EXIT
    # A verified success has already unregistered, verified and either removed the
    # root or preserved it for retained history. Never repeat cleanup or issue
    # another sensitive inventory from EXIT.
    if test "${root_removed:-0}" = 1 || test "${cleanup_verified:-0}" = 1; then
        if test "$status" -ne 0; then note "artifacts-preserved=$root"; fi
        exit "$status"
    fi
    unregister_attempt a || cleanup_failed=1
    unregister_attempt b || cleanup_failed=1
    # Reuse only a snapshot taken after those unregister attempts; otherwise take
    # one observation now. A previously refused inventory is never retried.
    if test "$cleanup_records_valid" = 1; then
        verify_cleanup "$cleanup_records" || cleanup_failed=1
    else
        verify_cleanup || cleanup_failed=1
    fi
    if test "$cleanup_failed" -ne 0; then
        note "CLEANUP INCOMPLETE: artifacts preserved at $root"
        test "$status" -ne 0 || status=70
    elif test "$status" -ne 0; then
        note "artifacts-preserved=$root"
    fi
    exit "$status"
}

record_field() { # block, field -> exactly one non-ambiguous value
    # Identity fields are evidence, so a missing or duplicated field is never a
    # value. The caller decides whether the observed value is the expected one.
    printf '%s\n' "$1" | awk -v field="$2" '
        {
            line = $0
            sub(/^[[:space:]]*/, "", line)
            prefix = field ":"
            if (index(line, prefix) == 1) {
                value = substr(line, length(prefix) + 1)
                sub(/^[[:space:]]*/, "", value)
                count++
                result = value
            }
        }
        END { if (count != 1) exit 1; print result }'
}

record_url_known() { # side, url -> 0 only for this owner's declared/controlled plists
    local side=$1 value=$2 plist app
    local -a apps
    plist=$(plist_for "$side")
    test -n "$plist" || return 1
    # Native SMAppService records carry the bundle-relative declared plist URL.
    test "$value" = "Contents/Library/LaunchAgents/$plist" && return 0
    case "$side" in
        a)
            if test "${layout:-}" = production-layout; then
                # The support app registers from its one immutable published
                # location. Desktop/preserved look-alikes are not controlled in
                # this layout, and a neighboring build key is foreign.
                test -n "${production_published:-}" || return 1
                apps=("$production_published")
            else
                if test -n "${desktop:-}"; then apps+=("$desktop/Contents/Runtimes/${a_basename:-A.app}"); fi
                if test -n "${preserved:-}"; then apps+=("$preserved/${a_basename:-A.app}"); fi
            fi
            ;;
        b)
            if test -n "${desktop:-}"; then apps+=("$desktop/Contents/Runtimes/${b_basename:-B.app}"); fi
            if test -n "${preserved:-}"; then apps+=("$preserved/${b_basename:-B.app}"); fi
            ;;
        *) return 1 ;;
    esac
    for app in "${apps[@]}"; do
        test "$value" = "$app/Contents/Library/LaunchAgents/$plist" && return 0
        test "$value" = "file://$app/Contents/Library/LaunchAgents/$plist" && return 0
    done
    return 1
}

# Classify one owner's service-record history after its unregister. Zero matching
# records is absence. Exactly one current-UID record is accepted only when every
# identity field matches this run and its disposition is explicitly disabled.
# Anything else is blocking evidence, never inferred absence.
cleanup_record_state() { # side, validated snapshot -> sets result/reason, 0 when accepted
    local side=$1 snapshot=$2 label bundle plist count block value
    cleanup_record_state_result=
    cleanup_record_state_reason=
    label=$(label_for "$side"); bundle=$(bundle_for "$side"); plist=$(plist_for "$side")
    if test -z "$label" || test -z "$bundle" || test -z "$plist"; then
        cleanup_record_state_reason='the owner identity is incomplete'
        return 1
    fi
    if ! count=$(record_count_in_snapshot "$label" "$snapshot"); then
        record_inventory_failed=1
        cleanup_record_state_reason='the service record inventory is unknown'
        return 1
    fi
    case "$count" in
        0)
            cleanup_record_state_result=absent
            return 0
            ;;
        1) ;;
        *)
            cleanup_record_state_reason="duplicate service records ($count)"
            return 1
            ;;
    esac
    if ! block=$(btm_agent_block_in_snapshot "$label" "$snapshot"); then
        record_inventory_failed=1
        cleanup_record_state_reason='the service record inventory is unknown'
        return 1
    fi
    if test -z "$block"; then
        cleanup_record_state_reason='the matching service record block is missing'
        return 1
    fi
    if ! value=$(record_field "$block" Identifier); then
        cleanup_record_state_reason='Identifier is missing or duplicated'
        return 1
    fi
    test "$value" = "8.$label" || {
        cleanup_record_state_reason="Identifier is foreign ($value)"
        return 1
    }
    if ! value=$(record_field "$block" Type); then
        cleanup_record_state_reason='Type is missing or duplicated'
        return 1
    fi
    test "$value" = 'agent (0x8)' || {
        cleanup_record_state_reason="Type is not the expected agent ($value)"
        return 1
    }
    if ! value=$(record_field "$block" 'Parent Identifier'); then
        cleanup_record_state_reason='Parent Identifier is missing or duplicated'
        return 1
    fi
    test "$value" = "2.$bundle" || {
        cleanup_record_state_reason="Parent Identifier is foreign ($value)"
        return 1
    }
    if ! value=$(record_field "$block" URL); then
        cleanup_record_state_reason='URL is missing or duplicated'
        return 1
    fi
    record_url_known "$side" "$value" || {
        cleanup_record_state_reason="URL is not a controlled plist location ($value)"
        return 1
    }
    if ! value=$(record_field "$block" Disposition); then
        cleanup_record_state_reason='Disposition is missing or duplicated'
        return 1
    fi
    case "$value" in
        '[disabled, allowed, notified] (0xa)'|'[disabled, allowed, not notified] (0x2)') ;;
        *)
            cleanup_record_state_reason="Disposition is not an exact supported disabled pair ($value)"
            return 1
            ;;
    esac
    cleanup_record_state_result=retained-history
    return 0
}

owner_identity_holds() { # side, output -> 0 only for exactly one exact identity
    local side=$1 output=$2 bundle label plist host expected
    bundle=$(field_once "$output" bundle-id) || return 1
    label=$(field_once "$output" label) || return 1
    plist=$(field_once "$output" plist-name) || return 1
    host=$(field_once "$output" host-id) || return 1
    expected=$(host_id_for "$side")
    test -n "$bundle" && test -n "$label" && test -n "$plist" && test -n "$host" || return 1
    test -n "$expected" || return 1
    test "$bundle" = "$(bundle_for "$side")" || return 1
    test "$label" = "$(label_for "$side")" || return 1
    test "$plist" = "$(plist_for "$side")" || return 1
    test "$host" = "$expected"
}

verify_cleanup_owner() { # side, post-cleanup snapshot, acknowledged unregister output
    local side=$1 snapshot=$2 unregister_output=$3
    local label plist expected executable out rc state count result status_after failures=0
    label=$(label_for "$side"); plist=$(plist_for "$side")
    if test -n "$unregister_output"; then
        if ! result=$(field_once "$unregister_output" result); then
            note "CLEANUP BLOCKED: $label unregister result is missing or duplicated"; failures=$((failures + 1))
        elif test "$result" != unregistered && test "$result" != already-unregistered; then
            note "CLEANUP BLOCKED: $label unregister result='$result'"; failures=$((failures + 1))
        fi
        if ! status_after=$(field_once "$unregister_output" status-after); then
            note "CLEANUP BLOCKED: $label unregister status-after is missing or duplicated"; failures=$((failures + 1))
        elif test "$status_after" != not-registered; then
            note "CLEANUP BLOCKED: $label unregister status-after='$status_after'"; failures=$((failures + 1))
        fi
        if ! owner_identity_holds "$side" "$unregister_output"; then
            note "CLEANUP BLOCKED: $label unregister identity is missing, duplicated or foreign"
            failures=$((failures + 1))
        fi
    else
        note "CLEANUP BLOCKED: $label has no acknowledged unregister output"
        failures=$((failures + 1))
    fi
    # A fresh owner API observation after the unregister is independent of the
    # mutation's own status-after and must explicitly report not-registered.
    executable=$(executable_for "$side")
    if test ! -x "$executable"; then
        note "CLEANUP UNKNOWN: no executable resolves for $label"; failures=$((failures + 1))
    else
        rc=0
        capture out run_bounded 30 "status-cleanup-$side" "$executable" status --plist-name "$plist" || rc=$?
        if ! record_owner_evidence "$side" cleanup-status "$rc" "$out"; then
            note "CLEANUP EVIDENCE FAILED: $label cleanup status output was not recorded"
            failures=$((failures + 1))
        fi
        if test "$rc" -ne 0; then
            note "CLEANUP UNKNOWN: status failed for $label"; failures=$((failures + 1))
        elif ! result=$(field_once "$out" result); then
            note "CLEANUP BLOCKED: $label status result is missing or duplicated"; failures=$((failures + 1))
        elif test "$result" != observed; then
            note "CLEANUP BLOCKED: $label status result='$result'"; failures=$((failures + 1))
        fi
        if test "$rc" -eq 0; then
            if ! status_after=$(field_once "$out" status-after); then
                note "CLEANUP BLOCKED: $label status-after is missing or duplicated"; failures=$((failures + 1))
            elif test "$status_after" != not-registered; then
                note "CLEANUP BLOCKED: $label status-after='$status_after'"; failures=$((failures + 1))
            fi
            if ! owner_identity_holds "$side" "$out"; then
                note "CLEANUP BLOCKED: $label status identity is missing, duplicated or foreign"
                failures=$((failures + 1))
            fi
        fi
    fi
    if ! state=$(job_state "$label"); then
        note "CLEANUP UNKNOWN: launchd inventory failed for $label"; failures=$((failures + 1))
    elif test "$state" = present; then
        note "CLEANUP BLOCKED: launchd job remains: $label"; failures=$((failures + 1))
    fi
    # Only this owner's exact fixture argv is relevant. A is still alive during
    # selective B cleanup and must not be adopted or signalled here.
    if ! state=$(process_state "$fixture_name" "side:$side"); then
        note "CLEANUP UNKNOWN: process inventory failed for $label"; failures=$((failures + 1))
    elif test "$state" = present; then
        note "CLEANUP BLOCKED: an owned fixture process remains: $label"; failures=$((failures + 1))
    fi
    if ! count=$(launch_agents_matches "$namespace"); then
        note "CLEANUP UNKNOWN: LaunchAgents inventory failed for $label"; failures=$((failures + 1))
    elif test "$count" != 0; then
        note "CLEANUP BLOCKED: a current-namespace LaunchAgents file was created: $label"
        failures=$((failures + 1))
    fi
    if cleanup_record_state "$side" "$snapshot"; then
        note "CLEANUP SERVICE: $label service=unregistered record=$cleanup_record_state_result"
        if test "$cleanup_record_state_result" = retained-history; then
            history_retained=1
        fi
    else
        if test "$cleanup_record_state_reason" = 'the service record inventory is unknown'; then
            note "CLEANUP UNKNOWN: $label service record inventory is unknown"
        else
            note "CLEANUP BLOCKED: $label record: $cleanup_record_state_reason"
        fi
        failures=$((failures + 1))
    fi
    test "$failures" -eq 0
}

verify_cleanup() { # [post-cleanup snapshot] -> failures, 0 when every owned observation is clean
    local snapshot=${1:-} failures=0 side outvar any_attempted=0
    for side in a b; do
        owner_attempted "$side" && any_attempted=1
    done
    # A failure before any registration attempt has no owner to unregister and
    # must not issue a sensitive inventory merely to prove that.
    test "$any_attempted" = 1 || return 0
    # One service-record observation covers both owners. A snapshot is accepted
    # only when the caller took it after the last registration/unregister effect.
    # Without one, take a fresh observation unless an earlier sensitive inventory
    # already failed: a refusal is reported as unknown and never retried here.
    if test -z "$snapshot" && test "$record_inventory_failed" -eq 0; then
        take_record_snapshot snapshot || snapshot=
        if test -n "$snapshot"; then
            cleanup_records=$snapshot
            cleanup_records_valid=1
        fi
    fi
    if test "${layout:-}" = legacy; then
        # The singleton key is assessed once through its actual registering owner.
        if owner_attempted a; then
            verify_cleanup_owner a "$snapshot" "${a_unregister_output:-}" || failures=$((failures + 1))
        elif owner_attempted b; then
            verify_cleanup_owner b "$snapshot" "${b_unregister_output:-}" || failures=$((failures + 1))
        fi
    else
        for side in a b; do
            owner_attempted "$side" || continue
            outvar="${side}_unregister_output"
            verify_cleanup_owner "$side" "$snapshot" "${!outvar:-}" || failures=$((failures + 1))
        done
    fi
    return "$failures"
}

# ---- Inputs, bundle construction and marker helpers. ----
field() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | tail -1; }
field_once() { # output, key -> exactly one value; exit 1 when absent or duplicated
    local count
    count=$(printf '%s\n' "$1" | grep -c "^$2=") || true
    test "$count" -eq 1 || return 1
    printf '%s\n' "$1" | sed -n "s/^$2=//p"
}
marker_field() { "$python_bin" -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$1" "$2" 2>/dev/null || printf '%s\n' 'missing'; }
marker_identity_holds() { # marker, generation, pid -> yes only when both match
    test "$(marker_field "$1" generation)" = "$2" && test "$(marker_field "$1" pid)" = "$3" \
        && printf 'yes\n' || printf 'no\n'
}

# Validate both current-run markers and derive one bounded observation window.
# Identity, a positive pid, a real generation and a finite, non-future start time
# are all required; malformed or foreign data never grants time. The result is the
# smaller of the total cap and the remaining fixture lifetime after its cleanup
# margin. A non-positive remainder is reported as an expired window.
marker_observation_budget() { # a-marker b-marker a-bundle a-label a-host b-bundle b-label b-host
    "$python_bin" - "$@" "$fixture_lifetime" "$fixture_cleanup_margin" "$observation_limit" <<'PY'
import json, math, sys, time

a_path, b_path = sys.argv[1], sys.argv[2]
expected = {"a": tuple(sys.argv[3:6]), "b": tuple(sys.argv[6:9])}
lifetime, margin, limit = (float(value) for value in sys.argv[9:12])
now = time.time()
starts = {}

def invalid(side, reason):
    print(f"observation-budget-invalid: {side} marker {reason}", file=sys.stderr)
    sys.exit(1)

for side, path in (("a", a_path), ("b", b_path)):
    try:
        with open(path, encoding="utf-8") as stream:
            marker = json.load(stream)
    except (OSError, ValueError) as error:
        invalid(side, f"is unreadable ({error.__class__.__name__})")
    if not isinstance(marker, dict):
        invalid(side, "is not an object")
    bundle, label, host = expected[side]
    if (
        marker.get("bundleID") != bundle
        or marker.get("label") != label
        or marker.get("hostID") != host
    ):
        invalid(side, "identity does not match this run")
    pid = marker.get("pid")
    if isinstance(pid, bool) or not isinstance(pid, int) or pid <= 0:
        invalid(side, "has no positive pid")
    generation = marker.get("generation")
    if not isinstance(generation, str) or not generation:
        invalid(side, "has no generation")
    started = marker.get("startedAt")
    if (
        isinstance(started, bool)
        or not isinstance(started, (int, float))
        or not math.isfinite(float(started))
        or started <= 0
    ):
        invalid(side, "has no finite start time")
    started = float(started)
    if started > now + 5.0:
        invalid(side, "start time is implausibly in the future")
    starts[side] = started

earliest = min(starts.values())
remaining = min(limit, earliest + lifetime - margin - now)
if remaining < 1:
    print(
        "observation-budget-expired: fixture-lifetime cleanup margin is insufficient",
        file=sys.stderr,
    )
    sys.exit(3)
print(int(remaining))
PY
}

# Read one line within the single observation window. Bash 3.2 reports EOF and a
# deadline as the same read status, so the elapsed seconds distinguish the report.
# The timer is never reset for a later prompt, and the input is never answered by
# the harness. An interrupting signal reaches the driver's own trap.
read_observation_line() { # variable-name, prompt
    local name=$1 prompt=$2 remaining started status=0 elapsed
    remaining=$(( observation_deadline - SECONDS ))
    if test "$remaining" -lt 1; then
        note 'UI INPUT TIMEOUT: the observation window expired'
        return 1
    fi
    printf '%s' "$prompt"
    started=$SECONDS
    IFS= read -r -t "$remaining" "$name" || status=$?
    if test "$status" -ne 0; then
        elapsed=$((SECONDS - started))
        if test "$elapsed" -ge "$remaining"; then
            note "UI INPUT TIMEOUT: no observation within ${remaining}s"
        else
            note 'UI INPUT END: the observation was not provided (end of input)'
        fi
        return 1
    fi
    return 0
}

# A TTY alone does not make an operator foreground terminal. This inspects the
# process metadata without consuming input: stdin's terminal must be the
# controlling terminal and this process group must be its foreground group. It
# establishes terminal context, never that a human supplied the input.
foreground_terminal_context() {
    "$python_bin" - 3<&0 <<'PY'
import ctypes
import os
import sys

# libproc reports the executable's controlling TTY device and foreground
# process group without executing a process-inspection command.
class BsdInfo(ctypes.Structure):
    _fields_ = [
        ("pbi_flags", ctypes.c_uint32),
        ("pbi_status", ctypes.c_uint32),
        ("pbi_xstatus", ctypes.c_uint32),
        ("pbi_pid", ctypes.c_uint32),
        ("pbi_ppid", ctypes.c_uint32),
        ("pbi_uid", ctypes.c_uint32),
        ("pbi_gid", ctypes.c_uint32),
        ("pbi_ruid", ctypes.c_uint32),
        ("pbi_rgid", ctypes.c_uint32),
        ("pbi_svuid", ctypes.c_uint32),
        ("pbi_svgid", ctypes.c_uint32),
        ("rfu_1", ctypes.c_uint32),
        ("pbi_comm", ctypes.c_char * 16),
        ("pbi_name", ctypes.c_char * 32),
        ("pbi_nfiles", ctypes.c_uint32),
        ("pbi_pgid", ctypes.c_uint32),
        ("pbi_pjobc", ctypes.c_uint32),
        ("e_tdev", ctypes.c_uint32),
        ("e_tpgid", ctypes.c_uint32),
        ("pbi_nice", ctypes.c_int32),
        ("pbi_start_tvsec", ctypes.c_uint64),
        ("pbi_start_tvusec", ctypes.c_uint64),
    ]

try:
    if not os.isatty(3):
        sys.exit(1)
    libproc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
    info = BsdInfo()
    size = ctypes.sizeof(info)
    if libproc.proc_pidinfo(os.getpid(), 3, 0, ctypes.byref(info), size) != size:
        sys.exit(1)
    stdin_device = os.fstat(3).st_rdev
except OSError:
    sys.exit(1)
# stdin's terminal must be the controlling terminal, and this process group
# must be the terminal's foreground group. This establishes context only.
if info.e_tdev != stdin_device:
    sys.exit(1)
if info.e_tpgid != os.getpgrp():
    sys.exit(1)
PY
}

wait_marker() { # path, seconds
    local path=$1 deadline=$(( SECONDS + $2 ))
    while test ! -f "$path"; do
        test $SECONDS -lt $deadline || return 1
        sleep 0.2
    done
}

service_log_tail() { # label
    local file="$logs/$1.err"
    test -f "$file" || return 0
    note "service-log for $1:"
    tail -5 "$file" | sed 's/^/  /'
}

wait_job() { # label, present|absent, seconds
    local label=$1 want=$2 deadline=$(( SECONDS + $3 )) rc=0
    while :; do
        rc=0
        run_bounded 15 "launchctl-wait-$label" "$launchctl_bin" print "gui/$EUID/$label" >/dev/null 2>&1 || rc=$?
        if test "$rc" -eq 0; then
            test "$want" = present && return 0
        elif test "$rc" -eq 113; then
            test "$want" = absent && return 0
        else
            note "WAIT UNKNOWN: launchctl print $label exit=$rc"
            return 1
        fi
        test $SECONDS -lt $deadline || return 1
        sleep 0.2
    done
}

job_state() { # label -> present|absent, exit 1 when the inventory is unknown
    local rc=0
    run_bounded 15 "launchctl-state-$1" "$launchctl_bin" print "gui/$EUID/$1" >/dev/null 2>&1 || rc=$?
    case "$rc" in
        0) printf 'present\n' ;;
        113) printf 'absent\n' ;;
        *) printf 'unknown\n'; return 1 ;;
    esac
}

# There is no service-record wait loop: `sfltool dumpbtm` is a sensitive inventory
# that may request authentication, so it is observed once after the existing cheap
# launchd wait and never polled, retried or prompted again automatically.

# Observe the namespace service records once for a phase. The caller assigns the
# snapshot directly (never through a command substitution) so the sticky failure
# flag reaches the EXIT trap: a refused inventory is reported, not retried.
require_record_snapshot() { # variable-name, description
    take_record_snapshot "$1" || fail "the service record inventory is unknown ($2)"
}

expect_record_count() { # description, label, snapshot, expected
    local count
    if ! count=$(record_count_in_snapshot "$2" "$3"); then
        # The snapshot was validated when observed, so this is unexpected. Mark the
        # inventory unusable before stopping, to keep the EXIT cleanup from making
        # another sensitive observation.
        record_inventory_failed=1
        fail "the service record inventory is unknown for $1"
    fi
    expect "$1" "$count" "$4"
}

write_plist() { # path, body
    local path=$1 body=$2
    {
        printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>'
        printf '%s\n' '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
        printf '%s\n' '<plist version="1.0"><dict>'
        printf '%s\n' "$body"
        printf '%s\n' '</dict></plist>'
    } > "$path"
    chmod 600 "$path"
    run_bounded 15 "plutil-$path" "$plutil_bin" -lint "$path" >/dev/null || fail "invalid plist: $path"
}

make_bundle() { # app, bundle-id, label, plist-name, marker, version, [ui-name], [signature-variable], [manifest-key], [deployment-namespace], [executable-name]
    local app=$1 bundle_id=$2 label=$3 plist_name=$4 marker=$5 version=$6
    local ui_name=${7:-} signature_variable=${8:-} manifest_key=${9:-} deployment_namespace=${10:-}
    local executable_name=${11:-hostlayout-fixture} signature
    local log="$logs/$label"
    local -a bundle_name_entries=('<key>CFBundleName</key><string>HostLayoutFixture</string>')
    if test -n "$ui_name"; then
        bundle_name_entries=(
            '<key>CFBundleName</key>'"<string>$ui_name</string>"
            '<key>CFBundleDisplayName</key>'"<string>$ui_name</string>"
        )
    fi
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources" \
        "$app/Contents/Library/LaunchAgents"
    chmod 700 "$app" "$app/Contents" "$app/Contents/MacOS" "$app/Contents/Helpers" \
        "$app/Contents/Resources" "$app/Contents/Library" "$app/Contents/Library/LaunchAgents"
    # launchd creates StandardOutPath/StandardErrorPath with its own default mode
    # rather than the shell umask. Create both at 0600 before the bundle is
    # published so the service never widens them at first write.
    for stream in out err; do
        (umask 077 && : > "$log.$stream")
        chmod 600 "$log.$stream"
    done
    cp "$binary" "$app/Contents/MacOS/$executable_name"
    chmod 700 "$app/Contents/MacOS/$executable_name"
    if test "$executable_name" = muxhaven-host; then
        cp "$binary" "$app/Contents/Helpers/muxhaven-hook"
        cp "$binary" "$app/Contents/Helpers/muxhaven-agent"
        chmod 700 "$app/Contents/Helpers/muxhaven-hook" "$app/Contents/Helpers/muxhaven-agent"
        mkdir -p "$app/Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources"
        printf 'fixture orchestration prompt\n' \
            > "$app/Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources/ClaudeAgentOrchestrationPrompt.md"
        chmod 600 "$app/Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources/ClaudeAgentOrchestrationPrompt.md"
    fi
    write_plist "$app/Contents/Info.plist" "$(printf '%s\n' \
        '<key>CFBundleIdentifier</key>'"<string>$bundle_id</string>" \
        '<key>CFBundleExecutable</key>'"<string>$executable_name</string>" \
        "${bundle_name_entries[@]}" \
        '<key>CFBundlePackageType</key><string>APPL</string>' \
        '<key>CFBundleShortVersionString</key><string>1</string>' \
        '<key>CFBundleVersion</key>'"<string>$version</string>" \
        '<key>LSMinimumSystemVersion</key><string>13.0</string>')"
    if test -n "$deployment_namespace"; then
        /usr/bin/python3 - "$app/Contents/Info.plist" "$deployment_namespace" <<'PY'
import plistlib, sys
path, namespace = sys.argv[1], sys.argv[2]
with open(path, "rb") as source:
    info = plistlib.load(source)
info["MuxHavenDeploymentNamespace"] = namespace
with open(path, "wb") as destination:
    plistlib.dump(info, destination, sort_keys=False)
PY
        chmod 600 "$app/Contents/Info.plist"
    fi
    if test -n "$manifest_key"; then
        printf '{"schema":1,"inputsSchema":1,"key":"%s"}\n' "$manifest_key" \
            > "$app/Contents/Resources/host-build.json"
        chmod 600 "$app/Contents/Resources/host-build.json"
    fi
    local program_arguments environment_entries=
    program_arguments='<string>'"$executable_name"'</string><string>serve</string>'\
'<string>--plist-name</string>'"<string>$plist_name</string>"\
'<string>--marker</string>'"<string>$marker</string>"
    if test "$executable_name" = muxhaven-host && test -n "$deployment_namespace"; then
        program_arguments='<string>'"$executable_name"'</string><string>--namespace</string>'"<string>$deployment_namespace</string>"
        environment_entries='<key>EnvironmentVariables</key><dict>'\
'<key>MUXHAVEN_FIXTURE_MARKER</key>'"<string>$marker</string>"\
'</dict>'
    fi
    write_plist "$app/Contents/Library/LaunchAgents/$plist_name" "$(printf '%s\n' \
        '<key>Label</key>'"<string>$label</string>" \
        '<key>BundleProgram</key>'"<string>Contents/MacOS/$executable_name</string>" \
        '<key>ProgramArguments</key><array>'"$program_arguments"'</array>' \
        "$environment_entries" \
        '<key>RunAtLoad</key><true/>' \
        '<key>ProcessType</key><string>Interactive</string>' \
        '<key>StandardOutPath</key>'"<string>$log.out</string>" \
        '<key>StandardErrorPath</key>'"<string>$log.err</string>")"
    # Signing the app seals its sole main executable, so do not sign that
    # executable separately: each standalone --sign is another private-key
    # operation (and possible authentication prompt) for no additional coverage.
    # The production-layout variant also carries one nested hook, so that helper
    # is signed inside-out before the app seals it.
    if test "$executable_name" = muxhaven-host; then
        run_bounded 120 "sign-hook-$bundle_id" "$codesign_bin" --force --sign "$identity" \
            "$app/Contents/Helpers/muxhaven-hook" 2>/dev/null \
            || fail_signing "the fixture hook was not signed: $bundle_id"
        run_bounded 120 "sign-agent-$bundle_id" "$codesign_bin" --force --sign "$identity" \
            "$app/Contents/Helpers/muxhaven-agent" 2>/dev/null \
            || fail_signing "the fixture agent helper was not signed: $bundle_id"
    fi
    run_bounded 120 "sign-bundle-$bundle_id" "$codesign_bin" --force --sign "$identity" --identifier "$bundle_id" "$app" 2>/dev/null \
        || fail_signing "the fixture bundle was not signed: $bundle_id"
    run_bounded 60 "verify-bundle-$bundle_id" "$codesign_bin" --verify --deep --strict "$app" \
        || fail_signing "the fixture bundle did not verify: $bundle_id"
    signature=$(run_bounded 30 "inspect-signature-$bundle_id" "$codesign_bin" -dv --verbose=4 "$app" 2>&1) \
        || fail_signing "the fixture signature was not inspectable: $bundle_id"
    case "$signature" in *'Authority=Developer ID Application:'*) ;; *) fail_signing 'signing class is not Developer ID Application' ;; esac
    case "$signature" in *'Timestamp='*) ;; *) fail_signing 'the fixture signature has no secure timestamp' ;; esac
    if test -n "$signature_variable"; then printf -v "$signature_variable" '%s' "$signature"; fi
    note "bundle=$bundle_id label=$label signature=developer-id-timestamped"
}

control() { # seconds label executable args...
    local seconds=$1 label=$2
    shift 2
    run_bounded "$seconds" "$label" "$@"
}

# A fresh status observation must prove this exact owner, enabled state, live
# marker and marker identity. The UI handoff never proceeds on a merely present
# label or a stale/foreign marker.
inspect_status_holds() { # side, status-output
    local side=$1 output=$2 marker value
    case "$side" in
        a) marker=$a_marker ;;
        b) marker=$b_marker ;;
        *) return 1 ;;
    esac
    owner_identity_holds "$side" "$output" || return 1
    value=$(field_once "$output" result) || return 1
    test "$value" = observed || return 1
    value=$(field_once "$output" status-after) || return 1
    test "$value" = enabled || return 1
    value=$(field_once "$output" marker-host-id-matches) || return 1
    test "$value" = true || return 1
    value=$(field_once "$output" marker-alive) || return 1
    test "$value" = true || return 1
    value=$(field_once "$output" marker-generation) || return 1
    test "$value" = "$(marker_field "$marker" generation)" || return 1
    value=$(field_once "$output" marker-pid) || return 1
    test "$value" = "$(marker_field "$marker" pid)" || return 1
}

observed_row_name_holds() { # display-name, declared-physical-basename, literal-observed-row
    test "$3" = "$1" || test "$3" = "$2"
}

# Registration and validated current-run backend identities are complete when this
# runs. It records that evidence privately, prints both expected UI identities, and
# performs only the human observation handoff. It deliberately does not run the
# relocation, selective-unregister or reuse experiments.
inspect_login_items_handoff() { # registration-records, a-register, b-register, a-signature, b-signature
    local registration_records=$1 a_register=$2 b_register=$3
    local a_signature=$4 b_signature=$5
    local a_status b_status rc seconds final_records
    local a_app_canonical b_app_canonical a_plist_directory b_plist_directory
    local a_plist_canonical b_plist_canonical
    local a_signature_authority b_signature_authority
    local a_signature_timestamp b_signature_timestamp
    local a_signature_cdhash b_signature_cdhash
    local a_marker_generation b_marker_generation a_marker_pid b_marker_pid
    local a_marker_started b_marker_started
    local a_observed b_observed attestation receipt observation

    owner_identity_holds a "$a_register" \
        || fail 'the A registration identity is missing, duplicated or foreign'
    owner_identity_holds b "$b_register" \
        || fail 'the B registration identity is missing, duplicated or foreign'
    registered_record_holds a "$registration_records" \
        || fail 'the A Login Items record is missing or does not match this run'
    registered_record_holds b "$registration_records" \
        || fail 'the B Login Items record is missing or does not match this run'

    rc=0
    capture a_status control 30 a-status-inspect "$a_exe" status --plist-name "$a_plist" --marker "$a_marker" || rc=$?
    record_owner_evidence a status "$rc" "$a_status" \
        || fail 'the A inspection status evidence could not be recorded'
    test "$rc" -eq 0 || fail "the A inspection status failed (exit $rc)"
    inspect_status_holds a "$a_status" \
        || fail 'the A inspection status identity, enabled state or live marker does not match this run'

    rc=0
    capture b_status control 30 b-status-inspect "$b_exe" status --plist-name "$b_plist" --marker "$b_marker" || rc=$?
    record_owner_evidence b status "$rc" "$b_status" \
        || fail 'the B inspection status evidence could not be recorded'
    test "$rc" -eq 0 || fail "the B inspection status failed (exit $rc)"
    inspect_status_holds b "$b_status" \
        || fail 'the B inspection status identity, enabled state or live marker does not match this run'

    test "$assertions_failed" -eq 0 \
        || fail "UI inspection backend assertions failed: $assertions_failed"

    seconds=$(marker_observation_budget "$a_marker" "$b_marker" \
        "$a_bundle" "$a_label" "$a_host_id" "$b_bundle" "$b_label" "$b_host_id") \
        || fail 'the UI observation window is unavailable: marker identity, start time or fixture lifetime is invalid'
    case "$seconds" in ''|*[!0-9]*) fail 'the UI observation window is not a bounded number of seconds' ;; esac
    test "$seconds" -ge 1 || fail 'the UI observation window has no usable time remaining'
    observation_deadline=$((SECONDS + seconds))

    a_app_canonical=$(cd -P "$a_app" && pwd -P) || fail 'the A bundle path is not canonical'
    b_app_canonical=$(cd -P "$b_app" && pwd -P) || fail 'the B bundle path is not canonical'
    a_plist_directory=$(cd -P "$a_app/Contents/Library/LaunchAgents" && pwd -P) \
        || fail 'the A declared plist directory is not canonical'
    b_plist_directory=$(cd -P "$b_app/Contents/Library/LaunchAgents" && pwd -P) \
        || fail 'the B declared plist directory is not canonical'
    a_plist_canonical="$a_plist_directory/$a_plist"
    b_plist_canonical="$b_plist_directory/$b_plist"

    a_signature_authority=$(printf '%s\n' "$a_signature" | sed -n 's/^Authority=//p' | head -1)
    b_signature_authority=$(printf '%s\n' "$b_signature" | sed -n 's/^Authority=//p' | head -1)
    a_signature_timestamp=$(field "$a_signature" Timestamp)
    b_signature_timestamp=$(field "$b_signature" Timestamp)
    a_signature_cdhash=$(field "$a_signature" CDHash)
    b_signature_cdhash=$(field "$b_signature" CDHash)
    case "$a_signature_authority" in 'Developer ID Application:'*) ;; *) fail 'the A signature authority is missing' ;; esac
    case "$b_signature_authority" in 'Developer ID Application:'*) ;; *) fail 'the B signature authority is missing' ;; esac
    test -n "$a_signature_timestamp" && test -n "$b_signature_timestamp" \
        || fail 'a fixture signature has no secure timestamp evidence'
    test -n "$a_signature_cdhash" && test -n "$b_signature_cdhash" \
        || fail 'a fixture signature has no CDHash evidence'
    record_owner_evidence a signature 0 "$a_signature" \
        || fail 'the A signature evidence could not be recorded'
    record_owner_evidence b signature 0 "$b_signature" \
        || fail 'the B signature evidence could not be recorded'

    a_marker_generation=$(marker_field "$a_marker" generation)
    b_marker_generation=$(marker_field "$b_marker" generation)
    a_marker_pid=$(marker_field "$a_marker" pid)
    b_marker_pid=$(marker_field "$b_marker" pid)
    a_marker_started=$(marker_field "$a_marker" startedAt)
    b_marker_started=$(marker_field "$b_marker" startedAt)

    receipt=$(printf '%s\n' \
        "run-id=$run_id" \
        "namespace=$namespace" \
        "mode=inspect-login-items" \
        "observation-limit=$observation_limit" \
        "fixture-lifetime=$fixture_lifetime" \
        "fixture-cleanup-margin=$fixture_cleanup_margin" \
        "a-name=$a_name" \
        "a-bundle-basename=$a_basename" \
        "a-app-path=$a_app_canonical" \
        "a-bundle-id=$a_bundle" \
        "a-label=$a_label" \
        "a-plist-name=$a_plist" \
        "a-declared-plist-path=$a_plist_canonical" \
        "a-host-id=$a_host_id" \
        "a-marker-generation=$a_marker_generation" \
        "a-marker-pid=$a_marker_pid" \
        "a-marker-started-at=$a_marker_started" \
        "a-record-identifier=8.$a_label" \
        "a-record-parent=2.$a_bundle" \
        "a-record-url=Contents/Library/LaunchAgents/$a_plist" \
        "a-signature-authority=$a_signature_authority" \
        "a-signature-timestamp=$a_signature_timestamp" \
        "a-signature-cdhash=$a_signature_cdhash" \
        "a-register-evidence=$evidence/a-register.txt" \
        "a-status-evidence=$evidence/a-status.txt" \
        "a-cleanup-status-evidence=$evidence/a-cleanup-status.txt" \
        "a-signature-evidence=$evidence/a-signature.txt" \
        "a-unregister-evidence=$evidence/a-unregister.txt" \
        "b-name=$b_name" \
        "b-bundle-basename=$b_basename" \
        "b-app-path=$b_app_canonical" \
        "b-bundle-id=$b_bundle" \
        "b-label=$b_label" \
        "b-plist-name=$b_plist" \
        "b-declared-plist-path=$b_plist_canonical" \
        "b-host-id=$b_host_id" \
        "b-marker-generation=$b_marker_generation" \
        "b-marker-pid=$b_marker_pid" \
        "b-marker-started-at=$b_marker_started" \
        "b-record-identifier=8.$b_label" \
        "b-record-parent=2.$b_bundle" \
        "b-record-url=Contents/Library/LaunchAgents/$b_plist" \
        "b-signature-authority=$b_signature_authority" \
        "b-signature-timestamp=$b_signature_timestamp" \
        "b-signature-cdhash=$b_signature_cdhash" \
        "b-register-evidence=$evidence/b-register.txt" \
        "b-status-evidence=$evidence/b-status.txt" \
        "b-cleanup-status-evidence=$evidence/b-cleanup-status.txt" \
        "b-signature-evidence=$evidence/b-signature.txt" \
        "b-unregister-evidence=$evidence/b-unregister.txt")
    write_private_file "$evidence/identity-receipt.txt" "$receipt" \
        || fail 'the private identity receipt could not be written'

    note "ui-observation-window=${seconds}s"
    note 'UI INSPECTION: open System Settings > General > Login Items & Extensions > Login Items.'
    note 'Row counts, row order and toggle state alone prove nothing; only the complete names below identify this run.'
    note "ui-name-a=$a_name"
    note "ui-name-b=$b_name"
    note "ui-expected-a-name=$a_name"
    note "ui-expected-a-basename=$a_basename"
    note "ui-expected-a-bundle=$a_app_canonical"
    note "ui-expected-a-bundle-id=$a_bundle"
    note "ui-expected-a-label=$a_label"
    note "ui-expected-a-host-id=$a_host_id"
    note "ui-expected-a-plist=$a_plist_canonical"
    note "ui-expected-b-name=$b_name"
    note "ui-expected-b-basename=$b_basename"
    note "ui-expected-b-bundle=$b_app_canonical"
    note "ui-expected-b-bundle-id=$b_bundle"
    note "ui-expected-b-label=$b_label"
    note "ui-expected-b-host-id=$b_host_id"
    note "ui-expected-b-plist=$b_plist_canonical"
    note 'ui-counts-order-toggle=not-identity-evidence'
    note 'A missing, altered, extra-suffix, truncated, duplicated, ambiguous or conflicting row must not be attested.'

    read_observation_line a_observed "Observed full name for $a_name or $a_basename: " \
        || fail 'the A row observation was not provided; UI inspection is incomplete'
    observed_row_name_holds "$a_name" "$a_basename" "$a_observed" \
        || fail 'UI OBSERVATION REJECTED: the A row is missing, truncated, duplicated or not this run'
    read_observation_line b_observed "Observed full name for $b_name or $b_basename: " \
        || fail 'the B row observation was not provided; UI inspection is incomplete'
    observed_row_name_holds "$b_name" "$b_basename" "$b_observed" \
        || fail 'UI OBSERVATION REJECTED: the B row is missing, truncated, duplicated or not this run'
    read_observation_line attestation \
        "Type $inspection_attestation only if BOTH rows show one of these exact full names and no truncated, duplicate, ambiguous or conflicting row: " \
        || fail 'the human attestation was not provided; UI inspection is incomplete'
    test "$attestation" = "$inspection_attestation" \
        || fail 'UI OBSERVATION REJECTED: the human attestation did not confirm both unambiguous rows'

    observation=$(printf '%s\n' \
        'status=accepted' \
        "a-observed-name=$a_observed" \
        "b-observed-name=$b_observed" \
        "attestation=$attestation")
    write_private_file "$evidence/observation.txt" "$observation" \
        || fail 'the private observation attestation could not be written'

    unregister_attempt b || fail 'the B UI inspection cleanup unregister failed'
    wait_job "$b_label" absent 15 || fail 'the B launchd job survived UI inspection cleanup'
    unregister_attempt a || fail 'the A UI inspection cleanup unregister failed'
    wait_job "$a_label" absent 15 || fail 'the A launchd job survived UI inspection cleanup'
    require_record_snapshot final_records 'after UI inspection cleanup'
    cleanup_records=$final_records
    cleanup_records_valid=1
    verify_cleanup "$final_records" || fail 'UI inspection cleanup verification found residue'
    cleanup_verified=1

    note 'INSPECTION PASS: both login-item identities were human-attested'
    finish_inspection_success
}

main() {
    root= identity= layout= candidate= inspect_login_items=0
    while test $# -gt 0; do
        case "$1" in
            --root) test $# -ge 2 || usage; root=$2; shift 2 ;;
            --signing-identity) test $# -ge 2 || usage; identity=$2; shift 2 ;;
            --layout) test $# -ge 2 || usage; layout=$2; shift 2 ;;
            --candidate) test $# -ge 2 || usage; candidate=$2; shift 2 ;;
            --inspect-login-items) inspect_login_items=1; shift ;;
            *) printf 'Refusing an unknown argument\n' >&2; exit 2 ;;
        esac
    done
    case "$layout" in legacy|versioned|production-layout|production-candidate) ;; *) usage ;; esac
    if test "$layout" = production-candidate; then
        test -n "$candidate" || usage
        test -z "$root" && test -z "$identity" || usage
    else
        test -z "$candidate" || usage
        test -n "$root" && test -n "$identity" || usage
    fi
    if test "$inspect_login_items" = 1 && test "$layout" != versioned; then
        printf 'Refusing --inspect-login-items: it is accepted only with --layout versioned\n' >&2
        exit 2
    fi
    if test "$inspect_login_items" = 1 && test ! -t 0; then
        printf 'Refusing --inspect-login-items: an interactive foreground terminal is required (stdin is not a TTY)\n' >&2
        exit 2
    fi
    if test "$inspect_login_items" = 1 && ! foreground_terminal_context; then
        printf 'Refusing --inspect-login-items: an interactive foreground controlling terminal is required (stdin must be the controlling terminal and this process group must be its foreground group)\n' >&2
        exit 2
    fi

    # The driver narrows PATH and the umask itself; sourcing leaves the caller's
    # environment untouched so the offline test can keep a fake-only PATH.
    export PATH=/usr/bin:/bin:/usr/sbin:/sbin
    umask 077

    test "$(uname -s)" = Darwin || fail 'a macOS host is required'
    test "$(uname -m)" = arm64 || fail 'an arm64 host is required'
    note "os=$(sw_vers -productVersion) arch=$(uname -m) layout=$layout"

    if test "$layout" = production-candidate; then
        assert_production_candidate "$candidate"
        return 0
    fi

    local repo fixture_source real_root root_mode temporary real_temporary
    repo=$(cd -P "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
    fixture_source="$repo/scripts/app/host-runtime-fixture.swift"
    test -f "$fixture_source" || fail 'the fixture source is missing'

    # ---- Refuse anything that is not this run's private disposable root. ----
    case "$root" in /*) ;; *) fail 'the root must be absolute' ;; esac
    case "$root" in *[!A-Za-z0-9/._-]*) fail 'the root may only contain safe path characters' ;; esac
    test -d "$root" && test ! -L "$root" || fail 'the root must be an existing real directory'
    real_root=$(cd -P "$root" && pwd -P) || fail 'the root is not resolvable'
    test "$real_root" = "$root" || fail 'the root must be canonical'
    test "$(stat -f %u "$root")" = "$EUID" || fail 'the root must be owned by the current user'
    root_mode=$(stat -f %Lp "$root")
    (( (8#$root_mode & 0077) == 0 )) || fail 'the root must not be group or other accessible'
    temporary=$(getconf DARWIN_USER_TEMP_DIR)
    real_temporary=$(cd -P "$temporary" && pwd -P) || fail 'no private temporary directory'
    case "$root/" in "$real_temporary"/*) ;; *) fail 'the root must be beneath the private user temporary directory' ;; esac
    case "$root/" in */Library/*|*/Applications/*) fail 'the root must not be an application or library storage location' ;; esac
    case "$root/" in "$repo"/*) fail 'the root must not be inside the checkout' ;; esac
    test -z "$(ls -A "$root")" || fail 'the root must be empty before a new run'

    # ---- Refuse ad-hoc or unknown signing identities. ----
    case "$identity" in -|ad-hoc|adhoc|"") fail 'an existing signing identity is required' ;; esac
    case "$identity" in */*|*$'\n'*) fail 'the signing identity must be a name or certificate hash' ;; esac
    run_bounded 30 identity-inventory "$security_bin" find-identity -v -p codesigning 2>/dev/null \
        | grep -F -- "$identity" >/dev/null \
        || fail 'the signing identity is not a valid code-signing identity'

    # ---- Fresh logical namespace, then refuse only collisions inside it. ----
    # Generate the run's namespace before any collision check. A collision is a
    # hard stop; this run never regenerates a second namespace. Services, records
    # and LaunchAgents files in other namespaces are unrelated and untouched.
    local run_id namespace records overrides collision_kind state production_key
    local a_name= b_name=
    run_id=$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
    test ${#run_id} -eq 12 || fail 'no random run identifier'
    namespace="$test_namespace.$run_id"

    # Physical basename and UI name are fixed before any bundle is written or
    # signed. Existing gates keep A.app/B.app and their HostLayoutFixture name.
    a_basename=A.app
    b_basename=B.app
    a_ui_name=
    b_ui_name=
    if test "$inspect_login_items" = 1; then
        a_name="MH-$run_id-A"
        b_name="MH-$run_id-B"
        a_basename="$a_name.app"
        b_basename="$b_name.app"
        a_ui_name="$a_name"
        b_ui_name="$b_name"
    fi

    a_bundle= b_bundle= a_label= b_label= a_plist= b_plist=
    if test "$layout" = production-layout; then
        production_key=$(printf '0%.0s' {1..52}; printf '%s' "$run_id")
        test ${#production_key} -eq 64 || fail 'no production-layout build key'
        fixture_name=muxhaven-host
        a_bundle="$namespace.hostruntime.$production_key"
        a_label="$namespace.host.$production_key"
        a_plist="$a_label.plist"
        b_bundle= b_label= b_plist=
    elif test "$layout" = versioned; then
        a_bundle="$namespace.runtime.a"; b_bundle="$namespace.runtime.b"
        a_label="$namespace.host.a"; b_label="$namespace.host.b"
        a_plist="$a_label.plist"; b_plist="$b_label.plist"
    else
        a_bundle="$namespace"; b_bundle="$namespace"
        a_label="$namespace.host"; b_label="$namespace.host"
        a_plist=MuxHavenHost.plist; b_plist=MuxHavenHost.plist
    fi

    # Only an actual submitted job or service record is a pre-existing service.
    # launchd keeps a non-service "disabled services" override entry after every
    # unregister; that bookkeeping is reported below, never treated as a live
    # service. A refused inventory is unknown, never an empty namespace.
    require_record_snapshot records 'preflight'
    if collision_kind=$(namespace_collision "$namespace" "$records"); then
        state=0
    else
        state=$?
    fi
    case "$state" in
        0) fail "a pre-existing $collision_kind uses this run's test namespace" ;;
        1) ;;
        *) fail 'the preflight inventory failed; unknown state' ;;
    esac
    # Scope process checks to this invocation's unique root/plist paths. A fixture
    # process from another run's namespace is unrelated and is never adopted.
    if ! state=$(process_state "$fixture_name" this-run); then
        fail 'the fixture process inventory failed; unknown state'
    fi
    test "$state" = absent || fail 'a fixture process for this run is already running'
    overrides=$(run_bounded 30 launchctl-disabled "$launchctl_bin" print-disabled "gui/$EUID") \
        || fail 'the launchd override inventory failed; unknown state'
    note "pre-existing-services=none launchd-override-residue=$(printf '%s\n' "$overrides" | grep -cF "$namespace" || true)"

    build="$root/build"
    state="$root/state"
    logs="$root/logs"
    desktop="$root/desktop"
    preserved="$root/preserved"
    evidence=
    mkdir -p "$build" "$state" "$logs" "$desktop" "$preserved"
    if test "$inspect_login_items" = 1; then
        evidence="$root/evidence"
        mkdir "$evidence" || fail 'the private inspection evidence directory could not be created'
        chmod 700 "$evidence"
    fi

    binary="$build/hostlayout-fixture"
    note 'building the GUI-less fixture executable'
    run_bounded 180 compile-fixture "$xcrun_bin" swiftc -swift-version 6 -O "$fixture_source" -o "$binary" \
        || fail 'the fixture did not compile'
    test -x "$binary" || fail 'the fixture executable is missing'

    trap cleanup_fixtures EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if test "$layout" = production-layout; then
        note "run-id=$run_id namespace=$namespace layout=production-layout"
        production_layout_gate
        return 0
    fi

    local a_marker="$state/a.json" b_marker="$state/b.json"
    local a_app="$desktop/Contents/Runtimes/$a_basename" b_app="$desktop/Contents/Runtimes/$b_basename"
    local a_exe="$a_app/Contents/MacOS/hostlayout-fixture" b_exe="$b_app/Contents/MacOS/hostlayout-fixture"

    local out rc a_result a_host_id a_observed_label b_result b_host_id b_observed_label
    local a_signature b_signature a_register_output b_register_output

    note "run-id=$run_id namespace=$namespace"
    make_bundle "$a_app" "$a_bundle" "$a_label" "$a_plist" "$a_marker" 1 "$a_ui_name" a_signature
    make_bundle "$b_app" "$b_bundle" "$b_label" "$b_plist" "$b_marker" 1 "$b_ui_name" b_signature

    # ---- A and B register themselves from inside the disposable desktop wrapper. ----
    a_registration_attempted=1
    rc=0
    capture out control 60 a-register "$a_exe" register --plist-name "$a_plist" || rc=$?
    a_register_output=$out
    record_owner_evidence a register "$rc" "$out" \
        || fail 'the A registration evidence could not be recorded'
    if test "$rc" -ne 0; then
        note "a-register-result=$(field "$out" result) exit=$rc"
        fail 'the A registration invocation failed; stop and inspect any OS approval requirement'
    fi
    a_result=$(field "$out" result); a_host_id=$(field "$out" host-id); a_observed_label=$(field "$out" label)
    note "a-register=$a_result"
    case "$a_result" in
        registered) ;;
        registered-requires-approval|requires-approval) fail 'A registration requires OS approval; stop for the operator' ;;
        *) fail "A registration did not enable its agent (result=$a_result)" ;;
    esac
    expect 'A registers its own agent' "$a_result" registered
    expect 'A is enabled after registration' "$(field "$out" status-after)" enabled
    wait_job "$a_label" present 15 || fail 'the A launchd job did not appear'
    wait_marker "$a_marker" 30 || { service_log_tail "$a_label"; fail 'the A heartbeat marker did not appear'; }
    local a_seq_before a_updated_before a_generation a_pid
    a_seq_before=$(marker_field "$a_marker" seq)
    a_updated_before=$(marker_field "$a_marker" updatedAt)
    a_generation=$(marker_field "$a_marker" generation)
    a_pid=$(marker_field "$a_marker" pid)

    b_registration_attempted=1
    rc=0
    capture out control 60 b-register "$b_exe" register --plist-name "$b_plist" || rc=$?
    b_register_output=$out
    record_owner_evidence b register "$rc" "$out" \
        || fail 'the B registration evidence could not be recorded'
    if test "$rc" -ne 0; then
        note "b-register-result=$(field "$out" result) exit=$rc"
        fail 'the B registration invocation failed; stop and inspect any OS approval requirement'
    fi
    b_result=$(field "$out" result); b_host_id=$(field "$out" host-id); b_observed_label=$(field "$out" label)
    note "b-register=$b_result"
    case "$b_result" in
        registered|reused) ;;
        registered-requires-approval|requires-approval) fail 'B registration requires OS approval; stop for the operator' ;;
        *) fail "B registration did not enable its agent (result=$b_result)" ;;
    esac
    expect 'B registers or reuses its own agent' "$b_result" "$(test "$layout" = versioned && echo registered || echo reused)"
    expect 'B is enabled after registration' "$(field "$out" status-after)" enabled
    if test "$layout" = versioned; then
        wait_job "$b_label" present 15 || fail 'the B launchd job did not appear'
        wait_marker "$b_marker" 30 || { service_log_tail "$b_label"; fail 'the B heartbeat marker did not appear'; }
    else
        # The singleton layout reuses the already registered label, so B never starts.
        wait_marker "$b_marker" 2 || true
    fi
    local a_records b_records b_seq_before b_generation b_pid a_record_count registration_records final_records
    # One observation after both registrations; reuse it for the A/B counts and,
    # for the versioned layout, the A Login Items record.
    require_record_snapshot registration_records 'after registration'
    a_records=$(record_count_in_snapshot "$a_label" "$registration_records") \
        || { record_inventory_failed=1; fail 'the A service record inventory failed'; }
    b_records=$(record_count_in_snapshot "$b_label" "$registration_records") \
        || { record_inventory_failed=1; fail 'the B service record inventory failed'; }
    b_seq_before=$(marker_field "$b_marker" seq)
    b_generation=$(marker_field "$b_marker" generation)
    b_pid=$(marker_field "$b_marker" pid)
    a_record_count=$a_records

    expect 'A and B share the logical test namespace' "$(namespace_relation)" shared
    expect_isolation labels 'A and B have different labels' \
        "$(test "$a_observed_label" != "$b_observed_label" && echo distinct || echo same)" distinct
    expect_isolation host-ids 'A and B have different Host identities' \
        "$(test -n "$a_host_id" && test "$a_host_id" != "$b_host_id" && echo distinct || echo same)" distinct
    expect_isolation registrations 'A and B are separately registered' \
        "$(test "$a_records" = 1 && test "$b_records" = 1 && test "$a_label" != "$b_label" && echo distinct || echo shared)" distinct
    expect_isolation b-instance 'B starts its own service instance' \
        "$(test -f "$b_marker" && test "$(marker_field "$b_marker" hostID)" = "$b_host_id" && test "$b_pid" != "$a_pid" && echo yes || echo no)" yes
    sleep 2
    expect_isolation b-heartbeat 'the B heartbeat sequence advances independently' \
        "$(test "$b_seq_before" -lt "$(marker_field "$b_marker" seq)" 2>/dev/null && echo yes || echo no)" yes

    if test "$inspect_login_items" = 1; then
        # The UI branch stops here: relocation, selective-unregister and reuse
        # experiments belong to the full versioned gate and are not repeated.
        inspect_login_items_handoff "$registration_records" "$a_register_output" \
            "$b_register_output" "$a_signature" "$b_signature"
        return 0
    fi

    if test "$layout" = legacy; then
        # The singleton negative control observes the shared registration and stops
        # before selective unregister, which would disturb the only service. The
        # shared key is assessed once through its actual registering owner (A).
        unregister_attempt a || fail 'cleanup could not unregister the singleton registration'
        expect 'the singleton unregister is acknowledged' "$(field "$a_unregister_output" result)" unregistered
        expect 'the singleton reports not-registered' "$(field "$a_unregister_output" status-after)" not-registered
        wait_job "$a_label" absent 15 || fail 'the singleton launchd job survived cleanup'
        require_record_snapshot cleanup_records 'after singleton cleanup'
        cleanup_records_valid=1
        verify_cleanup "$cleanup_records" || fail 'cleanup verification found residue'
        cleanup_verified=1
        evaluate_control || fail "legacy control failed: isolation='$isolation_failed_keys' expected='$isolation_expected_keys' general=$((assertions_failed - isolation_failures))"
        note "LEGACY CONTROL: singleton layout failed only the expected isolation assertions: $isolation_failed_keys"
        finish_success
        return 0
    fi

    # ---- Per-user storage: gui domain only, no legacy LaunchAgents file. ----
    local a_state= system_rc=0
    a_state=$(job_state "$a_label") || fail 'the A per-user launchd lookup is unknown'
    expect 'A is registered for this user' "$a_state" present
    run_bounded 15 launchctl-system-a "$launchctl_bin" print "system/$a_label" >/dev/null 2>&1 || system_rc=$?
    case "$system_rc" in
        113) expect 'A is absent from the system domain' absent absent ;;
        0) expect 'A is absent from the system domain' present absent ;;
        *) fail "the A system-domain lookup is unknown (exit $system_rc)" ;;
    esac
    local launch_agents_listing
    launch_agents_listing=$(launch_agents_matches "$namespace") \
        || fail 'the LaunchAgents inventory failed'
    expect 'no legacy LaunchAgents file was installed' "$launch_agents_listing" 0
    # Same post-registration observation: no new sensitive inventory for the
    # Login Items record.
    local a_btm
    a_btm=$(btm_agent_block_in_snapshot "$a_label" "$registration_records") \
        || fail 'the Login Items inventory failed'
    expect 'A appears as a Login Items background item' \
        "$(printf '%s\n' "$a_btm" | awk '$1 == "Type:" && $2 == "agent" { n++ } END { print n + 0 }')" 1
    expect 'A background item is parented to its own bundle' \
        "$(printf '%s\n' "$a_btm" | awk -v want="Parent Identifier: 2.$a_bundle" '{ line = $0; sub(/^[[:space:]]+/, "", line); if (line == want) n++ } END { print n + 0 }')" 1
    note "a-login-items-state=$(printf '%s' "$a_btm" | sed -n 's/^[[:space:]]*Disposition: //p' | head -1)"

    # ---- Heartbeat advances for both running generations. ----
    sleep 2
    expect_advance 'the A heartbeat sequence advances' "$a_seq_before" "$(marker_field "$a_marker" seq)"
    expect_advance 'the B heartbeat sequence advances' "$b_seq_before" "$(marker_field "$b_marker" seq)"
    expect 'the A heartbeat timestamp advances' "$(test "$(marker_field "$a_marker" updatedAt)" != "$a_updated_before" && echo yes || echo no)" yes

    local a_cdhash b_cdhash
    a_cdhash=$(run_bounded 30 inspect-a "$codesign_bin" -dv --verbose=4 "$a_app" 2>&1 | sed -n 's/^CDHash=//p') \
        || fail 'A signature inspection failed'
    b_cdhash=$(run_bounded 30 inspect-b "$codesign_bin" -dv --verbose=4 "$b_app" 2>&1 | sed -n 's/^CDHash=//p') \
        || fail 'B signature inspection failed'

    # ---- Remove the disposable desktop wrapper; both preserved support apps continue. ----
    mv "$a_app" "$preserved/$a_basename"
    a_app="$preserved/$a_basename"; a_exe="$a_app/Contents/MacOS/hostlayout-fixture"
    mv "$b_app" "$preserved/$b_basename"
    b_app="$preserved/$b_basename"; b_exe="$b_app/Contents/MacOS/hostlayout-fixture"
    /bin/rm -rf -- "$desktop"
    expect 'the desktop wrapper is gone' "$(test ! -e "$desktop" && echo yes || echo no)" yes
    run_bounded 60 verify-relocated-a "$codesign_bin" --verify --deep --strict "$a_app" || fail_signing 'A no longer verifies after relocation'
    run_bounded 60 verify-relocated-b "$codesign_bin" --verify --deep --strict "$b_app" || fail_signing 'B no longer verifies after relocation'
    expect 'the A signature is preserved after relocation' \
        "$(run_bounded 30 inspect-relocated-a "$codesign_bin" -dv --verbose=4 "$a_app" 2>&1 | sed -n 's/^CDHash=//p')" "$a_cdhash"
    expect 'the B signature is preserved after relocation' \
        "$(run_bounded 30 inspect-relocated-b "$codesign_bin" -dv --verbose=4 "$b_app" 2>&1 | sed -n 's/^CDHash=//p')" "$b_cdhash"

    rc=0
    capture out control 30 a-status-relocated "$a_exe" status --plist-name "$a_plist" --marker "$a_marker" || rc=$?
    test "$rc" -eq 0 || fail "A status failed after relocation (exit $rc)"
    expect 'A still reports enabled after relocation' "$(field "$out" status-after)" enabled
    expect 'A reports its own Host identity after relocation' "$(field "$out" host-id)" "$a_host_id"
    expect 'A heartbeat identity matches after relocation' "$(field "$out" marker-host-id-matches)" true
    rc=0
    capture out control 30 b-status-relocated "$b_exe" status --plist-name "$b_plist" --marker "$b_marker" || rc=$?
    test "$rc" -eq 0 || fail "B status failed after relocation (exit $rc)"
    expect 'B still reports enabled after relocation' "$(field "$out" status-after)" enabled
    expect 'B reports its own Host identity after relocation' "$(field "$out" host-id)" "$b_host_id"
    expect 'B heartbeat identity matches after relocation' "$(field "$out" marker-host-id-matches)" true
    expect 'B keeps its running generation across relocation' "$(field "$out" marker-generation)" "$b_generation"
    expect 'B keeps its service process across relocation' "$(field "$out" marker-pid)" "$b_pid"
    expect 'B marker identity holds across relocation' "$(marker_identity_holds "$b_marker" "$b_generation" "$b_pid")" yes

    # Fresh post-relocation samples: a later marker write must advance each
    # preserved support app, not merely exceed a value recorded before relocation.
    a_seq_before=$(marker_field "$a_marker" seq)
    local b_seq_relocated
    b_seq_relocated=$(marker_field "$b_marker" seq)
    sleep 2
    expect_advance 'A heartbeats after relocation' "$a_seq_before" "$(marker_field "$a_marker" seq)"
    expect 'A keeps its running generation across relocation' "$(marker_field "$a_marker" generation)" "$a_generation"
    expect_advance 'B heartbeats after relocation' "$b_seq_relocated" "$(marker_field "$b_marker" seq)"
    expect 'B keeps its running generation after relocation' "$(marker_field "$b_marker" generation)" "$b_generation"
    expect 'B marker identity holds after relocation' "$(marker_identity_holds "$b_marker" "$b_generation" "$b_pid")" yes

    # ---- Selective unregister: ending B must not disturb A. ----
    a_seq_before=$(marker_field "$a_marker" seq); a_updated_before=$(marker_field "$a_marker" updatedAt)
    unregister_attempt b || fail 'the B unregister invocation failed'
    out=$b_unregister_output
    expect 'B unregisters' "$(field "$out" result)" unregistered
    expect 'B is not registered afterwards' "$(field "$out" status-after)" not-registered
    wait_job "$b_label" absent 15 || fail 'the B launchd job did not disappear'
    local b_state= a_state= unregister_records
    # One observation after the unregister effect serves both the B cleanup
    # policy and the A survival checks. A record still present is classified by
    # exact identity and disposition, never by a zero-count-only assertion.
    require_record_snapshot unregister_records 'after B unregister'
    verify_cleanup_owner b "$unregister_records" "$b_unregister_output" \
        || fail 'B cleanup verification found blocked residue'
    b_state=$(job_state "$b_label") || fail 'the B launchd lookup after unregister is unknown'
    expect 'B has no launchd job after unregister' "$b_state" absent
    a_state=$(job_state "$a_label") || fail 'the A launchd lookup after B unregisters is unknown'
    expect 'A is still registered after B unregisters' "$a_state" present
    expect_record_count 'A keeps its service record after B unregisters' "$a_label" "$unregister_records" "$a_record_count"
    rc=0
    capture out control 30 b-status-unregistered "$b_exe" status --plist-name "$b_plist" || rc=$?
    test "$rc" -eq 0 || fail "B status failed after unregister (exit $rc)"
    expect 'a new B invocation reports not-registered' "$(field "$out" status-after)" not-registered
    rc=0
    capture out control 30 a-status-after-b "$a_exe" status --plist-name "$a_plist" --marker "$a_marker" || rc=$?
    test "$rc" -eq 0 || fail "A status failed after B unregisters (exit $rc)"
    expect 'A still reports enabled after B unregisters' "$(field "$out" status-after)" enabled
    expect 'A service process is still alive after B unregisters' "$(field "$out" marker-alive)" true
    sleep 2
    expect 'A keeps its generation after B unregisters' "$(marker_field "$a_marker" generation)" "$a_generation"
    expect_advance 'A heartbeat advances after B unregisters' "$a_seq_before" "$(marker_field "$a_marker" seq)"
    expect 'A heartbeat timestamp advances after B unregisters' \
        "$(test "$(marker_field "$a_marker" updatedAt)" != "$a_updated_before" && echo yes || echo no)" yes

    # ---- Reusing the identical key must not re-register or restart A. ----
    a_seq_before=$(marker_field "$a_marker" seq)
    rc=0
    capture out control 60 a-reuse "$a_exe" register --plist-name "$a_plist" --marker "$a_marker" || rc=$?
    test "$rc" -eq 0 || fail "the A reuse invocation failed (exit $rc)"
    expect 'an identical key is reused' "$(field "$out" result)" reused
    expect 'A is still enabled after reuse' "$(field "$out" status-after)" enabled
    sleep 2
    local reuse_records
    # One observation for the identical-key reuse phase.
    require_record_snapshot reuse_records 'after A reuse'
    expect_record_count 'reuse leaves the registration count unchanged' \
        "$a_label" "$reuse_records" "$a_record_count"
    expect 'reuse leaves the generation unchanged' "$(marker_field "$a_marker" generation)" "$a_generation"
    expect 'reuse leaves the observed marker generation unchanged' "$(field "$out" marker-generation)" "$a_generation"
    expect 'A service process is unchanged after reuse' "$(field "$out" marker-pid)" "$a_pid"
    expect_advance 'A heartbeat advances after reuse' "$a_seq_before" "$(marker_field "$a_marker" seq)"

    # ---- Explicit cleanup of exactly this run's fixtures. ----
    unregister_attempt a || fail 'the A cleanup unregister failed'
    out=$a_unregister_output
    expect 'A unregisters during cleanup' "$(field "$out" result)" unregistered
    expect 'A reports not-registered during cleanup' "$(field "$out" status-after)" not-registered
    wait_job "$a_label" absent 15 || fail 'the A launchd job survived cleanup'
    # One final observation after both owners unregistered; it also becomes the
    # valid post-cleanup snapshot for the EXIT trap if a later assertion fails.
    require_record_snapshot final_records 'after final cleanup'
    cleanup_records=$final_records
    cleanup_records_valid=1
    verify_cleanup "$final_records" || fail 'cleanup verification found residue'
    cleanup_verified=1

    evaluate_control || fail "versioned layout gate failed: $assertions_failed assertions failed"
    note 'GATE PASS: versioned layout, 0 failed assertions'
    finish_success
}

remove_root() {
    # The root is only removed after every assertion and cleanup check passed, so a
    # failure keeps its structural evidence for the operator.
    trap - EXIT
    /bin/rm -rf -- "$root"
    test ! -e "$root" || fail "the disposable root still exists: $root"
    root_removed=1
    note 'cleanup=root-removed'
}

finish_success() {
    # A verified success must not re-enter cleanup or inventory from EXIT. If an
    # exact disabled record remains, keep the root/evidence and report retained
    # metadata separately from the service cleanup that did occur.
    cleanup_verified=1
    if test "$history_retained" = 1; then
        note 'cleanup=services-unregistered history=retained-disabled'
        note "artifacts-preserved=$root"
        trap - EXIT
        return 0
    fi
    remove_root
}

finish_inspection_success() {
    # The UI branch is human-attested evidence, not a full versioned gate. Keep its
    # private receipt and attestation available even when service cleanup is clean.
    cleanup_verified=1
    if test "$history_retained" = 1; then
        note 'cleanup=services-unregistered history=retained-disabled'
    else
        note 'cleanup=services-unregistered history=absent'
    fi
    note "evidence=$evidence"
    note "artifacts-preserved=$root"
    trap - EXIT
    return 0
}

publish_support_once() { # signed source app, new destination
    local source=$1 destination=$2
    test ! -e "$destination" && test ! -L "$destination" \
        || fail "a production-layout runtime already occupies $destination"
    test -d "$(dirname "$destination")" && test ! -L "$(dirname "$destination")" \
        || fail 'the production-layout runtime parent is unsafe'
    /usr/bin/ditto "$source" "$destination" || fail 'the signed support app was not published'
    test -d "$destination" && test ! -L "$destination" || fail 'the published support app is not a directory'
}

publish_support_reuse() { # rebuilt signed source app, existing destination
    local source=$1 destination=$2
    local source_manifest destination_manifest
    test -d "$destination" && test ! -L "$destination" \
        || fail 'the published production-layout runtime is missing or linked'
    test -d "$source" && test ! -L "$source" || fail 'the rebuilt support app is unsafe'
    # Reuse is a no-op: never copy over an existing runtime. The caller asserts
    # the inode, signature and resources are unchanged; this only proves the
    # destination is still a valid signed app with its own manifest.
    source_manifest="$source/Contents/Resources/host-build.json"
    destination_manifest="$destination/Contents/Resources/host-build.json"
    test -f "$source_manifest" && test -f "$destination_manifest" \
        || fail 'a production-layout manifest is missing'
    run_bounded 60 verify-reused-runtime "$codesign_bin" --verify --deep --strict "$destination" \
        || fail_signing 'the reused production-layout runtime no longer verifies'
}

assert_support_app_resource() { # app, expected key, expected label, expected namespace
    local app=$1 expected_key=$2 expected_label=$3 expected_namespace=$4
    local actual_key actual_label actual_namespace
    test -f "$app/Contents/Resources/host-build.json" || fail 'the support app has no Host manifest'
    actual_key=$("$python_bin" - "$app/Contents/Resources/host-build.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    manifest = json.load(source)
assert manifest.get("schema") == 1 and manifest.get("inputsSchema") == 1
print(manifest["key"])
PY
    ) || fail 'the support app Host manifest is invalid'
    test "$actual_key" = "$expected_key" || fail "the support app Host key changed: $actual_key"
    actual_label=$("$python_bin" - "$app/Contents/Library/LaunchAgents/$expected_label.plist" \
        "$expected_label" "$expected_namespace" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as source:
    agent = plistlib.load(source)
assert agent.get("Label") == sys.argv[2]
assert agent.get("BundleProgram") == "Contents/MacOS/muxhaven-host"
assert agent.get("ProgramArguments") == ["muxhaven-host", "--namespace", sys.argv[3]]
assert isinstance((agent.get("EnvironmentVariables") or {}).get("MUXHAVEN_FIXTURE_MARKER"), str)
print(agent["Label"])
PY
    ) || fail 'the support app agent plist is invalid'
    test "$actual_label" = "$expected_label" || fail 'the support app agent label changed'
    actual_namespace=$("$python_bin" - "$app/Contents/Info.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as source:
    info = plistlib.load(source)
print(info.get("MuxHavenDeploymentNamespace", ""))
PY
    ) || fail 'the support app Info.plist is invalid'
    test "$actual_namespace" = "$expected_namespace" || fail 'the support app deployment namespace changed'
    test "$(stat -f %Lp "$app/Contents/Info.plist")" = 600 || fail 'the support app Info.plist is public'
    test "$(stat -f %Lp "$app/Contents/Resources/host-build.json")" = 600 \
        || fail 'the support app manifest is public'
    test "$(stat -f %Lp "$app/Contents/MacOS/muxhaven-host")" = 700 \
        || fail 'the support app Host is not owner-executable'
    test "$(stat -f %Lp "$app/Contents/Helpers/muxhaven-hook")" = 700 \
        || fail 'the support app hook is not owner-executable'
    test "$(stat -f %Lp "$app/Contents/Helpers/muxhaven-agent")" = 700 \
        || fail 'the support app agent helper is not owner-executable'
    test -f "$app/Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources/ClaudeAgentOrchestrationPrompt.md" \
        || fail 'the support app is missing the agent orchestration prompt'
}

# Static validation for a signed release support app. It proves only the
# distribution artifact shape; it never registers, observes or unregisters a
# service. Publication permissions and staging remain later native acceptance.
assert_production_candidate() { # signed support app
    local app=$1 support_namespace support_key
    case "$app" in /*) ;; *) fail 'the candidate must be an absolute path' ;; esac
    case "/$app/" in */../*|*/./*) fail 'the candidate path must be canonical' ;; esac
    test -d "$app" && test ! -L "$app" || fail 'the candidate must be a real app directory'
    test "$(stat -f %u "$app")" = "$EUID" || fail 'the candidate must be owned by the current user'
    run_bounded 120 candidate-signature "$codesign_bin" --verify --deep --strict "$app" \
        || fail_signing 'the candidate support app is not signed or does not verify'
    support_namespace=$("$python_bin" - "$app/Contents/Info.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as source:
    info = plistlib.load(source)
if info.get("MuxHavenDeploymentNamespace") != "org.muxhaven.local.app":
    raise SystemExit("the candidate namespace is not the distribution namespace")
if info.get("CFBundleExecutable") != "muxhaven-host" or info.get("CFBundlePackageType") != "APPL":
    raise SystemExit("the candidate bundle metadata is invalid")
print(info["MuxHavenDeploymentNamespace"])
PY
    ) || fail 'the candidate Info.plist is not a production support app'
    support_key=$("$python_bin" - "$app/Contents/Resources/host-build.json" <<'PY'
import json, re, sys
with open(sys.argv[1], encoding="utf-8") as source:
    manifest = json.load(source)
if manifest.get("schema") != 1 or manifest.get("inputsSchema") != 1:
    raise SystemExit("the candidate manifest schema is invalid")
key = manifest.get("key")
if not isinstance(key, str) or re.fullmatch(r"[0-9a-f]{64}", key) is None:
    raise SystemExit("the candidate manifest key is invalid")
print(key)
PY
    ) || fail 'the candidate Host manifest is missing or invalid'
    "$python_bin" - "$app" "$support_namespace" "$support_key" <<'PY' || fail 'the candidate support app shape is invalid'
import pathlib, plistlib, sys
app = pathlib.Path(sys.argv[1]); namespace = sys.argv[2]; key = sys.argv[3]
info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
assert info["CFBundleIdentifier"] == f"{namespace}.hostruntime.{key}"
for relative in ("Contents/MacOS/muxhaven-host", "Contents/Helpers/muxhaven-hook",
                 "Contents/Helpers/muxhaven-agent",
                 "Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources/ClaudeAgentOrchestrationPrompt.md",
                 "Contents/Resources/host-build.json"):
    assert (app / relative).is_file(), relative
for relative in ("Contents/Resources/release-source.json", "Contents/Resources/runtime-build.json"):
    assert not (app / relative).exists(), relative
agents = app / "Contents/Library/LaunchAgents"
entries = sorted(path.name for path in agents.iterdir())
assert entries == [f"{namespace}.host.{key}.plist"], entries
agent = plistlib.loads((agents / entries[0]).read_bytes())
assert agent["Label"] == f"{namespace}.host.{key}"
assert agent["BundleProgram"] == "Contents/MacOS/muxhaven-host"
assert agent["ProgramArguments"] == ["muxhaven-host", "--namespace", namespace]
PY
    note "STATIC CANDIDATE PASS: namespace=$support_namespace key=$support_key"
    note 'registration=NOT RUN status=NOT RUN unregister=NOT RUN'
}

# Opt-in native production-layout proof. The app is signed into a disposable
# desktop, copied once into the immutable runtime root, rebuilt as a fresh
# desktop, and reused at the same key without any registration mutation. It uses
# only the generated test namespace; no production identifier is registered.
production_layout_gate() {
    local support="$desktop/Contents/Helpers/MuxHavenHostRuntime.app"
    local published_root="$root/Runtimes/$production_key"
    local out rc result inode_before cdhash_before generation pid seq_before
    local registered_records replaced_records final_records count_before count_after
    production_published="$published_root/MuxHavenHostRuntime.app"
    a_basename=MuxHavenHostRuntime.app
    a_bundle="$namespace.hostruntime.$production_key"
    a_label="$namespace.host.$production_key"
    a_plist="$a_label.plist"
    a_marker="$root/state/a.json"
    fixture_name=muxhaven-host

    mkdir -m 700 "$root/Runtimes" "$published_root" || fail 'the production-layout runtime root was not created'
    mkdir -p "$root/state"
    make_bundle "$support" "$a_bundle" "$a_label" "$a_plist" "$a_marker" 1 "" "" \
        "$production_key" "$namespace" muxhaven-host
    publish_support_once "$support" "$production_published"
    assert_support_app_resource "$production_published" "$production_key" "$a_label" "$namespace"

    a_registration_attempted=1
    rc=0
    capture out control 60 production-register \
        "$production_published/Contents/MacOS/muxhaven-host" register --plist-name "$a_plist" \
        --marker "$a_marker" || rc=$?
    test "$rc" -eq 0 || fail "the production-layout registration invocation failed (exit $rc)"
    result=$(field "$out" result)
    test "$result" = registered || fail "the production-layout registration did not enable its agent (result=$result)"
    expect 'the production-layout support agent registers itself' "$result" registered
    expect 'the production-layout agent is enabled' "$(field "$out" status-after)" enabled
    a_host_id=$(field "$out" host-id)
    test -n "$a_host_id" || fail 'the production-layout owner host identity is missing'
    wait_job "$a_label" present 15 || fail 'the production-layout launchd job did not appear'
    wait_marker "$a_marker" 30 || { service_log_tail "$a_label"; fail 'the production-layout heartbeat marker did not appear'; }
    generation=$(marker_field "$a_marker" generation)
    pid=$(marker_field "$a_marker" pid)
    seq_before=$(marker_field "$a_marker" seq)
    require_record_snapshot registered_records 'after production-layout registration'
    count_before=$(record_count_in_snapshot "$a_label" "$registered_records") \
        || { record_inventory_failed=1; fail 'the production-layout service record inventory failed'; }
    expect 'the production-layout owner has one service record' "$count_before" 1
    inode_before=$(stat -f %i "$production_published")
    cdhash_before=$(run_bounded 30 inspect-production "$codesign_bin" -dv --verbose=4 "$production_published" 2>&1 \
        | sed -n 's/^CDHash=//p') || fail_signing 'the production-layout signature was not inspectable'
    test -n "$cdhash_before" || fail_signing 'the production-layout signature has no CDHash'

    # A desktop-only rebuild must not replace the immutable runtime. Reuse is a
    # pure destination check: no registration, no unregister and no copy.
    /bin/rm -rf -- "$desktop"
    make_bundle "$support" "$a_bundle" "$a_label" "$a_plist" "$a_marker" 1 "" "" \
        "$production_key" "$namespace" muxhaven-host
    publish_support_reuse "$support" "$production_published"
    expect 'same-key reuse keeps the published runtime inode' \
        "$(stat -f %i "$production_published")" "$inode_before"
    expect 'same-key reuse keeps the published signature' \
        "$(run_bounded 30 inspect-reused "$codesign_bin" -dv --verbose=4 "$production_published" 2>&1 \
            | sed -n 's/^CDHash=//p')" "$cdhash_before"
    assert_support_app_resource "$production_published" "$production_key" "$a_label" "$namespace"
    expect 'the disposable desktop was rebuilt for the replacement proof' "$(test -d "$desktop" && echo yes || echo no)" yes
    run_bounded 60 verify-relocated-production "$codesign_bin" --verify --deep --strict "$production_published" \
        || fail_signing 'the production-layout support app no longer verifies after desktop replacement'

    # Status is the only observation here; it must not mutate registration state.
    rc=0
    capture out control 30 production-status "$production_published/Contents/MacOS/muxhaven-host" \
        status --plist-name "$a_plist" --marker "$a_marker" || rc=$?
    test "$rc" -eq 0 || fail "the production-layout status invocation failed (exit $rc)"
    expect 'the reused runtime remains observed' "$(field "$out" result)" observed
    expect 'the reused runtime remains enabled' "$(field "$out" status-after)" enabled
    expect 'same-key reuse keeps the running generation' "$(marker_field "$a_marker" generation)" "$generation"
    expect 'same-key reuse keeps the running process' "$(marker_field "$a_marker" pid)" "$pid"
    expect 'same-key reuse keeps the observed marker generation' "$(field "$out" marker-generation)" "$generation"
    require_record_snapshot replaced_records 'after production-layout desktop replacement'
    count_after=$(record_count_in_snapshot "$a_label" "$replaced_records") \
        || { record_inventory_failed=1; fail 'the replacement service record inventory failed'; }
    expect 'desktop replacement leaves the registration count unchanged' "$count_after" "$count_before"
    sleep 2
    expect_advance 'the production-layout heartbeat advances after replacement' \
        "$seq_before" "$(marker_field "$a_marker" seq)"

    unregister_attempt a || fail 'the production-layout cleanup unregister failed'
    out=$a_unregister_output
    expect 'the production-layout owner unregisters' "$(field "$out" result)" unregistered
    expect 'the production-layout owner reports not-registered' "$(field "$out" status-after)" not-registered
    wait_job "$a_label" absent 15 || fail 'the production-layout launchd job survived cleanup'
    require_record_snapshot final_records 'after production-layout cleanup'
    verify_cleanup "$final_records" || fail 'production-layout cleanup verification found residue'
    cleanup_verified=1
    evaluate_control || fail "production-layout gate failed: $assertions_failed assertions failed"
    note 'PRODUCTION LAYOUT PASS: same-key reuse, zero registration mutations and unchanged generation across desktop replacement'
    finish_success
}

if test "${BASH_SOURCE[0]}" = "$0"; then
    main "$@"
fi
