#!/usr/bin/env python3
"""Offline regression checks for the Host-layout fixture harness.

These tests source the harness and exercise its assertion, inventory, cleanup,
control and cancellation helpers with fake external commands. They never sign,
register, launch or inspect a live service, and they never answer an
authentication prompt.

Isolation rules enforced here:

* The harness is sourced with ``PATH`` containing only a private fake bin. Every
  sensitive tool variable (codesign, plutil, launchctl, sfltool, pgrep, ps,
  security, xcrun) is replaced with a fail-fast fake *before* any test body runs,
  so a reviewed helper that reaches a real system binary fails loudly instead of
  touching the machine. One source-default regression leaves ``launchctl_bin`` at
  its default, prints it and checks filesystem metadata only; it never executes the
  binary. Harmless text utilities are explicitly whitelisted.
* The only process execution outside the fakes is the fixture source compiled
  locally and its ``serve`` marker branches (explicit and production-layout
  ``--namespace`` grammar), run in a private directory; those branches return
  before ``SMAppService`` is constructed.
* ``run_driver`` additionally runs the harness's real ``main`` against filesystem
  lifecycle fakes. It executes inside ``sandbox-exec`` with the real sensitive
  binaries denied by path, because ``main`` narrows ``PATH`` to system directories.
"""

from __future__ import annotations

import json
import os
import plistlib
import pty
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
from pathlib import Path
from typing import Callable

SCRIPT = Path(__file__).with_name("check-host-runtime-layout.sh")
FIXTURE_SOURCE = Path(__file__).with_name("host-runtime-fixture.swift")

# Text and filesystem utilities with no service, signing or authentication
# surface. Reachable only through this whitelist.
HARMLESS = (
    "awk", "sed", "grep", "tail", "head", "ls", "stat", "od", "tr", "mkdir",
    "chmod", "cp", "mv", "rm", "sleep", "cat", "uname", "sw_vers", "getconf",
    "touch", "id", "dirname", "basename", "env", "wc",
)

# Every one of these can sign, enumerate services, change login items or inspect
# processes. None may be reachable while a test body runs.
SENSITIVE = (
    "codesign", "plutil", "launchctl", "sfltool", "pgrep", "ps", "security",
    "xcrun",
)

# Absolute paths deliberately allowed: python3 executes only the harness's own
# inline scripts, and the Swift compiler produces a local, uninstalled binary.
WHITELISTED_ABSOLUTE = ("/usr/bin/python3",)

# `main` narrows PATH to these directories before invoking a tool. Resolve the
# deny list with filesystem lookups against the same search order; nothing here
# executes the resolved tools. Both the directory entry and its canonical path
# are denied so a symlinked alias cannot bypass a literal rule.
SYSTEM_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"


def sensitive_executable_paths(
    names: tuple[str, ...] = SENSITIVE, search_path: str = SYSTEM_PATH
) -> tuple[str, ...]:
    """Resolve every sensitive tool in *search_path* without running it."""
    resolved: list[str] = []
    missing: list[str] = []
    for name in names:
        matches = []
        for directory in search_path.split(os.pathsep):
            candidate = Path(directory) / name
            if candidate.is_file() and os.access(candidate, os.X_OK):
                matches.append(candidate)
        if not matches:
            missing.append(name)
        for candidate in matches:
            resolved.append(str(candidate))
            resolved.append(str(candidate.resolve()))
    if missing:
        raise AssertionError(f"sensitive tools are not resolvable: {', '.join(missing)}")
    return tuple(dict.fromkeys(resolved))


def driver_sandbox_profile(denied_paths: tuple[str, ...]) -> str:
    """Build the driver's allow-default profile with one literal exec deny per path."""
    for path in denied_paths:
        if not path.startswith("/"):
            raise AssertionError(f"sandbox deny path is not absolute: {path}")
    return (
        "(version 1)\n(allow default)\n"
        + "".join(f'(deny process-exec (literal "{path}"))\n' for path in denied_paths)
    )


def synthetic_uuid(tag: int) -> str:
    """A fixed, valid UUID for a synthetic inventory section."""
    return f"00000000-0000-4000-8001-{tag:012d}"


def native_item(
    number: int,
    identifier: str | None,
    *,
    parent: str | None = None,
    extra: str = "",
    disposition: str | None = "allowed",
    record_type: str = "agent",
    url: str | None = None,
) -> str:
    """One native-style ``#n:`` item block.

    ``identifier=None`` omits the field; an empty string writes an empty value.
    Values stay opaque so unrelated identifiers with spaces or no numeric prefix
    exercise the current-user compatibility rule instead of a stricter domain.
    """
    lines = [
        f" #{number}:",
        f"                 UUID: {synthetic_uuid(number)}",
        "                 Name: Synthetic item",
        f"                 Type: {record_type}",
    ]
    if disposition is not None:
        lines.append(f"                 Disposition: {disposition}")
    if identifier is not None:
        lines.append(f"                 Identifier: {identifier}")
    if url is not None:
        lines.append(f"                 URL: {url}")
    if parent is not None:
        lines.append(f"    Parent Identifier: {parent}")
    if extra:
        lines.append(extra)
    return "\n".join(lines)


def native_section(
    uid: int,
    items: list[str],
    *,
    header: str | None = None,
    include_items: bool = True,
) -> str:
    """One native per-UID dump section: separator, header, metadata and items."""
    header = header or f" Records for UID {uid} : {synthetic_uuid(800 + abs(uid))}"
    lines = [
        "========================",
        header,
        "========================",
        "",
        " ServiceManagement migrated: yes",
        " LaunchServices registered: yes",
        "",
    ]
    if include_items:
        lines.append(" Items:")
    lines.append("")
    for item in items:
        lines.extend(item.splitlines())
        lines.append("")
    return "\n".join(lines)


def native_dump(sections: list[tuple[int, list[str]]]) -> str:
    """Join native per-UID sections into one synthetic ``dumpbtm`` observation."""
    return "\n".join(native_section(uid, items) for uid, items in sections) + "\n"


def wait_for_owned_writers(run_root: Path, timeout: float = 5.0) -> None:
    """Revoke remaining leases and wait for every owned writer to self-exit.

    The ownership token is created before a writer starts and removed only by that
    writer after its bookkeeping is clean. Revoking the lease therefore cannot erase
    accounting for a slow writer. Only the token is observed; no saved pid is read
    or signalled.
    """
    writer_dir = run_root / "writers"
    owned: list[str] = []
    if writer_dir.is_dir():
        for token in sorted(writer_dir.glob("*.owned")):
            side = token.stem
            owned.append(side)
            (writer_dir / f"{side}.lease").unlink(missing_ok=True)
        # A lease without an ownership token has no known live writer to wait for.
        for lease in writer_dir.glob("*.lease"):
            lease.unlink(missing_ok=True)
    deadline = time.monotonic() + timeout
    while owned and time.monotonic() < deadline:
        owned = [side for side in owned if (writer_dir / f"{side}.owned").exists()]
        if owned:
            time.sleep(0.05)
    if owned:
        # Recheck once after the deadline so a token removed during the last sleep
        # does not produce a false timeout.
        owned = [side for side in owned if (writer_dir / f"{side}.owned").exists()]
    if owned:
        raise AssertionError(
            "marker writer(s) did not stop within "
            f"{timeout:g}s after lease revocation: {', '.join(owned)}"
        )


FAIL_FAST = """#!/bin/bash
printf '%s %s\\n' "$0" "$*" >> "$FAKE_ATTEMPT_LOG"
printf 'fake-refused=%s\\n' "$(basename "$0")" >&2
exit 97
"""

# Offline lifecycle fakes. The harness's real driver (main) runs against these:
# every sensitive binary is replaced, the fixture executable is a shell script and
# no launchd, SMAppService, signing or Login Items surface is reached. Service
# state lives under FAKE_ROOT; invocation counters live outside it so a passing run
# that removes its disposable root still leaves observable evidence.
FIXTURE_DRIVER = """#!/bin/bash
set -u
root=$FAKE_ROOT
layout=$FAKE_LAYOUT
app=$(cd -P "$(dirname "$0")/../.." && pwd -P)
info=$app/Contents/Info.plist
bundle=$(/usr/bin/python3 -c 'import plistlib,sys; print(plistlib.load(open(sys.argv[1],"rb"))["CFBundleIdentifier"])' "$info")
case "$app" in
    *-B.app|*/B.app) side=b ;;
    *-A.app|*/A.app) side=a ;;
    *) side=a ;;
esac
# Host identity is derived from the signed deployment identity. The versioned
# bundles differ; the legacy singleton does not, so both sides collapse to one.
if test "$layout" = versioned || test "$layout" = production-layout; then host=host-$side; else host=legacy-host; fi
mode=${1:-}
shift || true
plist=
marker=
while test $# -gt 0; do
    case "$1" in
        --plist-name) plist=$2; shift 2 ;;
        --marker) marker=$2; shift 2 ;;
        *) shift ;;
    esac
done
if test "$layout" = versioned || test "$layout" = production-layout; then
    label=$(/usr/bin/python3 -c 'import plistlib,sys; print(plistlib.load(open(sys.argv[1],"rb"))["Label"])' "$app/Contents/Library/LaunchAgents/$plist")
else
    label=$bundle.host
fi
test -n "$marker" || marker=$root/state/$side.json
printf '%s %s %s\\n' "$side" "$mode" "$label" >> "$FAKE_FIXTURE_LOG"

identity_output() {
    printf 'bundle-id=%s\\nlabel=%s\\nplist-name=%s\\nhost-id=%s\\n' "$bundle" "$label" "$plist" "$host"
}
marker_value() {
    /usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$1" "$2" 2>/dev/null
}
emit_marker() {
    test -f "$marker" || return 0
    printf 'marker-seq=%s\\n' "$(marker_value "$marker" seq)"
    printf 'marker-updated-at=%s\\n' "$(marker_value "$marker" updatedAt)"
    printf 'marker-pid=%s\\n' "$(marker_value "$marker" pid)"
    printf 'marker-generation=%s\\n' "$(marker_value "$marker" generation)"
    pid=$(marker_value "$marker" pid)
    if kill -0 "$pid" 2>/dev/null; then printf 'marker-alive=true\\n'; else printf 'marker-alive=false\\n'; fi
    if test "$(marker_value "$marker" hostID)" = "$host"; then printf 'marker-host-id-matches=true\\n'; else printf 'marker-host-id-matches=false\\n'; fi
}
stop_writer() {
    # The writer is owned by an explicit per-side lease plus an ownership token,
    # not by a saved numeric pid. Revoking the lease tells the writer to finish,
    # but the token remains until the writer itself exits. A stale or foreign pid
    # file is never signalled.
    local lease=$root/writers/$side.lease
    test -f "$lease" || return 0
    rm -f "$lease"
    local owned=$root/writers/$side.owned
    local attempt
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        test -f "$owned" || break
        sleep 0.05
    done
}
start_writer() {
    mkdir -p "$root/state" "$root/pids" "$root/cmd" "$root/writers"
    writer_script=$root/writer-$side.sh
    cat > "$writer_script" <<'WRITER'
#!/bin/bash
set -u
marker=$1
bundle=$2
generation=$3
host=$4
label=$5
lease=$6
root=$7
side=$8
owner=$9
sequence=0
started=$(date +%s)
while test -e "$lease"; do
    temporary=$marker.tmp.$$
    printf '{"bundleID":"%s","generation":"%s","hostID":"%s","label":"%s","pid":%s,"seq":%s,"startedAt":%s,"updatedAt":%s}\n' \
        "$bundle" "$generation" "$host" "$label" "$$" "$sequence" "$started" "$(date +%s)" > "$temporary" \
        && mv "$temporary" "$marker"
    sequence=$((sequence + 1))
    sleep 0.2
done
# A delayed self-exit keeps the ownership token discoverable after lease
# revocation; the Python finalizer waits on that token, never on a saved pid.
if test "${FAKE_WRITER_EXIT_DELAY:-0}" != 0; then
    sleep "$FAKE_WRITER_EXIT_DELAY"
fi
if test "$(cat "$root/pids/$side.pid" 2>/dev/null)" = "$$"; then
    rm -f "$root/pids/$side.pid"
fi
rm -f "$root/cmd/$$"
rm -f "$owner"
WRITER
    chmod 700 "$writer_script"
    if test "$layout" = versioned || test "$layout" = production-layout; then generation="$side-$label"; else generation="singleton-$label"; fi
    owner=$root/writers/$side.owned
    : > "$owner"
    lease=$root/writers/$side.lease
    : > "$lease"
    "$writer_script" "$marker" "$bundle" "$generation" "$host" "$label" "$lease" "$root" "$side" "$owner" \
        </dev/null >/dev/null 2>&1 &
    pid=$!
    printf '%s\n' "$pid" > "$root/pids/$side.pid"
    if test "$layout" = production-layout; then
        namespace=${label%.host.*}
        printf '%s --namespace %s\n' "$app/Contents/MacOS/muxhaven-host" "$namespace" > "$root/cmd/$pid"
    else
        printf '%s serve --plist-name %s --marker %s\n' "$app/Contents/MacOS/hostlayout-fixture" "$plist" "$marker" > "$root/cmd/$pid"
    fi
}
case "$mode" in
    register)
        if test "${FAKE_REGISTER_FAIL:-0}" = 1 && test "$side" = a; then
            printf 'result=registered-requires-approval\\nstatus-after=requires-approval\\n'
            exit 4
        fi
        mkdir -p "$root/jobs" "$root/service-state" "$root/state"
        if test -f "$root/jobs/$label"; then
            result=reused
            if test "${FAKE_REUSE_FAIL:-0}" = 1; then
                identity_output
                printf 'result=%s\\nstatus-after=enabled\\n' "$result"
                exit 9
            fi
        else
            : > "$root/jobs/$label"
            : > "$root/service-state/$label"
            result=registered
            start_writer
            # Test-only stale bookkeeping: a foreign pid plus matching synthetic
            # command text must never become signal authority. The Python teardown
            # regression plants this to prove an unrelated process survives.
            if test -n "${FAKE_STALE_PID:-}"; then
                printf '%s\n' "$FAKE_STALE_PID" > "$root/pids/stale.pid"
                printf '%s serve --plist-name stale.plist --marker %s\n' \
                    "$app/Contents/MacOS/hostlayout-fixture" "$root/state/a.json" \
                    > "$root/cmd/$FAKE_STALE_PID"
            fi
        fi
        identity_output
        printf 'result=%s\\nstatus-after=enabled\\n' "$result"
        emit_marker
        ;;
    unregister)
        if test -f "$root/jobs/$label"; then rm -f "$root/jobs/$label"; result=unregistered; else result=already-unregistered; fi
        stop_writer
        if test "${FAKE_LINGER_A:-0}" = 1 && test "$side" = a; then
            :
        else
            rm -f "$root/service-state/$label"
        fi
        if test "${FAKE_HISTORY:-0}" = 1; then
            mkdir -p "$root/history"
            : > "$root/history/$label"
        else
            rm -f "$root/history/$label"
        fi
        identity_output
        printf 'result=%s\\nstatus-after=not-registered\\n' "$result"
        emit_marker
        ;;
    status)
        if test -f "$root/jobs/$label"; then after=enabled; else after=not-registered; fi
        identity_output
        printf 'result=observed\\nstatus-after=%s\\n' "$after"
        emit_marker
        ;;
    serve) exit 0 ;;
    *) exit 2 ;;
esac
"""

SFLTOOL_DRIVER = """#!/bin/bash
set -u
n=$(cat "$FAKE_SFLTOOL_COUNT" 2>/dev/null || printf '0')
n=$((n + 1))
printf '%s\\n' "$n" > "$FAKE_SFLTOOL_COUNT"
directory=$FAKE_ROOT/service-state
labels=
count=0
if test -d "$directory"; then
    for file in "$directory"/*; do
        test -e "$file" || continue
        label=$(basename "$file")
        count=$((count + 1))
        labels=${labels:+$labels,}$label
    done
fi
printf '%s:%s\\n' "$n" "$labels" >> "$FAKE_SFLTOOL_LOG"
if test -n "${FAKE_SFLTOOL_FAIL_ON:-}" && test "$n" = "$FAKE_SFLTOOL_FAIL_ON"; then
    printf 'fake-sfltool-denied\\n' >&2
    exit 77
fi
if test -n "${FAKE_SFLTOOL_NOISE_ON:-}" && test "$n" = "$FAKE_SFLTOOL_NOISE_ON"; then
    printf 'not a recognised inventory\\n'
    exit 0
fi
# Native macOS 26 `sfltool dumpbtm` shape: one section per UID whose header is
# ` Records for UID <uid> : <UUID>`, then an ` Items:` marker and ` #n:` blocks.
# The unrelated sections carry deliberately opaque identifiers; only the current
# user's section is relevant to the fixture records.
native_header() { # uid, header uuid
    printf '========================\\n Records for UID %s : %s\\n========================\\n\\n' "$1" "$2"
    printf ' ServiceManagement migrated: yes\\n LaunchServices registered: yes\\n\\n Items:\\n\\n'
}
native_item() { # index, identifier, parent identifier, type, disposition, url
    printf ' #%s:\\n' "$1"
    printf '                 UUID: 00000000-0000-4000-8001-%012d\\n' "$1"
    printf '                 Name: Synthetic item\\n'
    printf '                 Type: %s\\n' "${4:-agent (0x8)}"
    printf '                 Disposition: %s\\n' "${5:-[enabled, allowed, notified] (0xb)}"
    printf '                 Identifier: %s\\n' "$2"
    if test -n "${6:-}"; then printf '                 URL: %s\\n' "$6"; fi
    if test -n "$3"; then printf '    Parent Identifier: %s\\n' "$3"; fi
    printf '\\n'
}
native_header 900000000002 00000000-0000-4000-8000-900000000002
native_item 1 'Unknown Developer' ''
native_item 2 'opaque identifier with spaces' ''
native_header 900000000000 00000000-0000-4000-8000-900000000000
native_item 1 '2.unprefixed.opaque' ''
native_header "$EUID" 00000000-0000-4000-8000-000000000501
index=0
if test -d "$directory"; then
    for file in "$directory"/*; do
        test -e "$file" || continue
        label=$(basename "$file")
        index=$((index + 1))
        case "$FAKE_LAYOUT" in
            versioned)
                case "$label" in
                    *.host.a) bundle=${label%.host.a}.runtime.a ;;
                    *.host.b) bundle=${label%.host.b}.runtime.b ;;
                    *) bundle=$label ;;
                esac
                plist=$label.plist
                ;;
            production-layout)
                suffix=${label##*.}
                bundle=${label%.host.*}.hostruntime.$suffix
                plist=$label.plist
                ;;
            legacy) bundle=${label%.host}; plist=MuxHavenHost.plist ;;
            *) bundle=$label; plist=$label.plist ;;
        esac
        native_item "$index" "8.$label" "2.$bundle" 'agent (0x8)' '[enabled, allowed, notified] (0xb)' "Contents/Library/LaunchAgents/$plist"
    done
fi
# An exact disabled record is retained history, never an active service. Its
# identifier, parent bundle and bundle-relative declared plist URL must match.
history=$FAKE_ROOT/history
if test -d "$history"; then
    for file in "$history"/*; do
        test -e "$file" || continue
        label=$(basename "$file")
        index=$((index + 1))
        case "$FAKE_LAYOUT" in
            versioned)
                case "$label" in
                    *.host.a) bundle=${label%.host.a}.runtime.a ;;
                    *.host.b) bundle=${label%.host.b}.runtime.b ;;
                    *) bundle=$label ;;
                esac
                plist=$label.plist
                ;;
            production-layout)
                suffix=${label##*.}
                bundle=${label%.host.*}.hostruntime.$suffix
                plist=$label.plist
                ;;
            legacy) bundle=${label%.host}; plist=MuxHavenHost.plist ;;
            *) bundle=$label; plist=$label.plist ;;
        esac
        history_url="Contents/Library/LaunchAgents/$plist"
        if test "$FAKE_LAYOUT" = production-layout; then
            case "${FAKE_HISTORY_URL_MODE:-relative}" in
                absolute) history_url="$FAKE_ROOT/Runtimes/$suffix/MuxHavenHostRuntime.app/$history_url" ;;
                file) history_url="file://$FAKE_ROOT/Runtimes/$suffix/MuxHavenHostRuntime.app/$history_url" ;;
            esac
        fi
        native_item "$index" "8.$label" "2.$bundle" 'agent (0x8)' '[disabled, allowed, notified] (0xa)' "$history_url"
    done
fi
if test -n "${FAKE_FOREIGN_NAMESPACE:-}"; then
    index=$((index + 1))
    native_item "$index" "8.$FAKE_FOREIGN_NAMESPACE.host.a" "2.$FAKE_FOREIGN_NAMESPACE.runtime.a" \
        'agent (0x8)' '[disabled, allowed, notified] (0xa)' \
        "Contents/Library/LaunchAgents/$FAKE_FOREIGN_NAMESPACE.host.a.plist"
fi
# An opaque identifier in the current user's own section must not invalidate the
# inventory or match the test namespace.
index=$((index + 1))
native_item "$index" 'Unknown Developer' ''
"""

LAUNCHCTL_DRIVER = """#!/bin/bash
set -u
root=$FAKE_ROOT
case "${1:-}" in
    print)
        target=${2:-}
        case "$target" in
            gui/$EUID)
                printf 'gui/%s = {\\n\\tservices = {\\n\\t\\t100\\t-\\tcom.apple.sentinel\\n' "$EUID"
                for file in "$root"/jobs/*; do
                    test -e "$file" || continue
                    printf '\\t\\t200\\t-\\t%s\\n' "$(basename "$file")"
                done
                if test -n "${FAKE_FOREIGN_NAMESPACE:-}"; then
                    printf '\\t\\t300\\t-\\t%s.host.a\\n' "$FAKE_FOREIGN_NAMESPACE"
                fi
                printf '\\t}\\n}\\n'
                ;;
            gui/$EUID/*)
                label=${target##*/}
                if test -e "$root/jobs/$label"; then exit 0; else exit 113; fi
                ;;
            system/*) exit 113 ;;
            *) exit 113 ;;
        esac
        ;;
    print-disabled) printf 'disabled services = {\\n}\\n' ;;
    *) exit 2 ;;
esac
"""

PGREP_DRIVER = """#!/bin/bash
set -u
found=0
for file in "$FAKE_ROOT"/pids/*.pid; do
    test -e "$file" || continue
    cat "$file"
    found=1
done
test "$found" = 1 || exit 1
"""

PS_DRIVER = """#!/bin/bash
set -u
pid=
while test $# -gt 0; do
    case "$1" in
        -p) pid=$2; shift 2 ;;
        *) shift ;;
    esac
done
test -n "$pid" || exit 1
cat "$FAKE_ROOT/cmd/$pid" 2>/dev/null || exit 1
"""

XCRUN_DRIVER = """#!/bin/bash
set -u
output=
while test $# -gt 0; do
    case "$1" in
        -o) output=$2; shift 2 ;;
        *) shift ;;
    esac
done
test -n "$output" || exit 2
cp "$FAKE_FIXTURE_SCRIPT" "$output"
chmod 755 "$output"
"""

CODESIGN_DRIVER = """#!/bin/bash
if test -n "${FAKE_CODESIGN_LOG:-}"; then
    printf '%s\\n' "$*" >> "$FAKE_CODESIGN_LOG"
fi
case "$*" in
    *-dv*)
        printf 'CDHash=fixture-cdhash\\n'
        printf 'Authority=Developer ID Application: Fixture Test\\n'
        printf 'Timestamp=Oct 30, 2026\\n'
        ;;
esac
exit 0
"""


def build_fakebin(fakebin: Path) -> None:
    if fakebin.exists():
        return
    fakebin.mkdir()
    for name in HARMLESS:
        source = shutil.which(name, path="/usr/bin:/bin:/usr/sbin:/sbin")
        if source is not None:
            (fakebin / name).symlink_to(source)
    for name in SENSITIVE:
        path = fakebin / name
        path.write_text(FAIL_FAST)
        path.chmod(0o755)


class ForkedTerminalProcess:
    """A forked inspect driver with test-owned stdout/stderr pipes."""

    def __init__(
        self,
        pid: int,
        arguments: list[str],
        stdout_fd: int,
        stderr_fd: int,
    ) -> None:
        self.pid = pid
        self.args = list(arguments)
        self.returncode: int | None = None
        self.stdout = os.fdopen(stdout_fd, "rb", buffering=0)
        self.stderr = os.fdopen(stderr_fd, "rb", buffering=0)

    def poll(self) -> int | None:
        if self.returncode is None:
            pid, status = os.waitpid(self.pid, os.WNOHANG)
            if pid == self.pid:
                self.returncode = os.waitstatus_to_exitcode(status)
        return self.returncode

    def wait(self, timeout: float) -> int:
        deadline = time.monotonic() + timeout
        while self.poll() is None:
            if time.monotonic() >= deadline:
                raise subprocess.TimeoutExpired(self.args, timeout)
            time.sleep(0.02)
        return self.returncode

    def send_signal(self, number: int) -> None:
        os.kill(self.pid, number)


class HarnessOfflineTests(unittest.TestCase):
    def start_harness(
        self,
        body: str,
        temporary: Path,
        *,
        default_launchctl: bool = False,
        stdin: int | None = None,
    ) -> tuple[subprocess.Popen[str], Path]:
        fakebin = temporary / "bin"
        build_fakebin(fakebin)
        home = temporary / "home"
        home.mkdir(mode=0o700)
        env = {
            "HOME": str(home),
            # No system bin directories: a reviewed harness cannot reach the real
            # sfltool/launchctl/codesign even if it forgets an override.
            "PATH": str(fakebin),
            "TMPDIR": str(temporary),
            "FAKE_ATTEMPT_LOG": str(temporary / "attempted-tools"),
            "FAKEBIN": str(fakebin),
        }
        launchctl_override = "" if default_launchctl else "launchctl_bin=$FAKEBIN/launchctl\n"
        prelude = textwrap.dedent(
            f"""
            set +e
            source "$1" >/dev/null 2>&1
            source_status=$?
            set +e
            if test "$source_status" -ne 0; then
                printf 'SOURCE_FAILED=%s\\n' "$source_status"
                exit "$source_status"
            fi
            printf 'path=%s\\n' "$PATH"
            python_bin=/usr/bin/python3
            codesign_bin=$FAKEBIN/codesign
            plutil_bin=$FAKEBIN/plutil
            {launchctl_override}sfltool_bin=$FAKEBIN/sfltool
            pgrep_bin=$FAKEBIN/pgrep
            ps_bin=$FAKEBIN/ps
            security_bin=$FAKEBIN/security
            xcrun_bin=$FAKEBIN/xcrun
            """
        )
        script = prelude + textwrap.dedent(body)
        process = subprocess.Popen(
            ["/bin/bash", "-c", script, "offline-test", str(SCRIPT)],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            start_new_session=True,
            stdin=stdin,
        )
        return process, fakebin

    def run_harness(
        self,
        body: str,
        temporary: Path,
        *,
        default_launchctl: bool = False,
        stdin: int | None = None,
    ) -> subprocess.CompletedProcess[str]:
        process, fakebin = self.start_harness(
            body, temporary, default_launchctl=default_launchctl, stdin=stdin
        )
        stdout, stderr = process.communicate(timeout=40)
        self.fakebin_for_cleanup = fakebin
        return subprocess.CompletedProcess(process.args, process.returncode, stdout, stderr)

    def prepare_driver(
        self, layout: str, temporary: Path, environment: dict[str, str] | None = None
    ) -> tuple[dict[str, str], Path, Path]:
        """Create the fake-only environment for a real ``main`` invocation."""
        temporary = temporary.resolve()
        fakebin = temporary / "bin"
        build_fakebin(fakebin)
        fixture = temporary / "fixture-driver.sh"
        fixture.write_text(FIXTURE_DRIVER)
        fixture.chmod(0o755)
        counters = temporary / "counters"
        counters.mkdir()
        fakes = {
            "sfltool": SFLTOOL_DRIVER,
            "launchctl": LAUNCHCTL_DRIVER,
            "pgrep": PGREP_DRIVER,
            "ps": PS_DRIVER,
            "xcrun": XCRUN_DRIVER,
            "codesign": CODESIGN_DRIVER,
            "plutil": "exit 0\n",
            "security": f"printf '  1) ABC \"Fixture Test\"\\n'\n",
        }
        for name, body in fakes.items():
            self.fake(fakebin, name, body)
        counter = counters / "sfltool"
        counter.write_text("0\n")
        log = counters / "sfltool-invocations"
        fixture_log = counters / "fixture-invocations"
        codesign_log = counters / "codesign-invocations"
        run_root = temporary / "run"
        run_root.mkdir(mode=0o700)
        env = {
            "HOME": str(temporary / "home"),
            "PATH": str(fakebin),
            "TMPDIR": str(temporary),
            "FAKE_ATTEMPT_LOG": str(temporary / "attempted-tools"),
            "FAKEBIN": str(fakebin),
            # main() does not reset the tool variables; bind every sensitive tool
            # to its fake in the environment so no default real path is reachable.
            "python_bin": "/usr/bin/python3",
            "codesign_bin": str(fakebin / "codesign"),
            "plutil_bin": str(fakebin / "plutil"),
            "launchctl_bin": str(fakebin / "launchctl"),
            "sfltool_bin": str(fakebin / "sfltool"),
            "pgrep_bin": str(fakebin / "pgrep"),
            "ps_bin": str(fakebin / "ps"),
            "security_bin": str(fakebin / "security"),
            "xcrun_bin": str(fakebin / "xcrun"),
            "FAKE_ROOT": str(run_root),
            "FAKE_LAYOUT": layout,
            "FAKE_FIXTURE_SCRIPT": str(fixture),
            "FAKE_SFLTOOL_COUNT": str(counter),
            "FAKE_SFLTOOL_LOG": str(log),
            "FAKE_FIXTURE_LOG": str(fixture_log),
            "FAKE_CODESIGN_LOG": str(codesign_log),
        }
        if environment:
            env.update(environment)
        # `main` narrows PATH itself, so a bare name would reach the real tool even
        # though the fakes are on PATH. Deny execution of every executable a bare
        # name resolves to on the narrowed path: a regression fails with a reported
        # error instead of touching the machine. Resolution is a filesystem lookup;
        # the sensitive binaries are never executed to build this profile.
        sandbox = temporary / "driver-profile.sb"
        sandbox.write_text(driver_sandbox_profile(sensitive_executable_paths()))
        return env, run_root, counters

    @staticmethod
    def driver_arguments(run_root: Path, layout: str, *, inspect: bool) -> list[str]:
        arguments = [
            "/usr/bin/sandbox-exec",
            "-f",
            str(run_root.parent / "driver-profile.sb"),
            "/bin/bash",
            str(SCRIPT),
            "--root",
            str(run_root),
            "--signing-identity",
            "Fixture Test",
            "--layout",
            layout,
        ]
        if inspect:
            arguments.append("--inspect-login-items")
        return arguments

    def assert_driver_used_only_fakes(self, temporary: Path, counters: Path) -> None:
        attempted = temporary.resolve() / "attempted-tools"
        if attempted.exists():
            raise AssertionError(f"a sensitive tool was invoked:\n{attempted.read_text()}")
        counters.mkdir(exist_ok=True)

    def run_driver(
        self,
        layout: str,
        temporary: Path,
        environment: dict[str, str] | None = None,
        *,
        inspect: bool = False,
    ) -> subprocess.CompletedProcess[str]:
        """Run the real ``main`` driver against filesystem/process-boundary fakes.

        All service, signing, launchd and inventory tools are fakes; the fixture
        executable compiled by the driver is replaced by FIXTURE_DRIVER through the
        xcrun fake. No real service surface is reachable from the fake-only PATH.
        """
        temporary = temporary.resolve()
        env, run_root, counters = self.prepare_driver(layout, temporary, environment)
        try:
            process = subprocess.run(
                self.driver_arguments(run_root, layout, inspect=inspect),
                text=True,
                capture_output=True,
                env=env,
                timeout=180,
                stdin=subprocess.DEVNULL,
            )
        finally:
            # The driver unregisters its fixtures through the fake, which revokes
            # the writer lease. A failed run must not leave one behind either, so
            # revoke every remaining lease and wait for each ownership token to be
            # removed by its writer at self-exit. No saved pid is signalled.
            wait_for_owned_writers(run_root)
        self.assert_driver_used_only_fakes(temporary, counters)
        process.counters = counters  # type: ignore[attr-defined]
        return process

    def run_inspect_driver(
        self,
        temporary: Path,
        *,
        answers: list[str] | None = None,
        answer_factory: Callable[[str], list[str]] | None = None,
        eof_after_run_id: bool = False,
        signal_after: str | None = None,
        environment: dict[str, str] | None = None,
        terminal_context: str = "foreground",
        timeout: float = 180.0,
    ) -> subprocess.CompletedProcess[str]:
        """Run inspect mode with a controlled PTY stdin and no automatic answers.

        ``terminal_context`` selects the real terminal relationship: a genuine
        foreground controlling PTY, an unattached PTY, or a controlling PTY whose
        process group is in the background. Answers are supplied by the test at a
        deliberate point, never by a production branch that ignores interactivity.
        """
        temporary = temporary.resolve()
        env, run_root, counters = self.prepare_driver("versioned", temporary, environment)
        stdout_read, stdout_write = os.pipe()
        stderr_read, stderr_write = os.pipe()
        arguments = self.driver_arguments(run_root, "versioned", inspect=True)
        holder_file = temporary / "background-inspect-holder.pid"
        if terminal_context == "unattached":
            master, slave = pty.openpty()
            pid = os.fork()
            if pid == 0:
                try:
                    os.dup2(slave, 0)
                    os.dup2(stdout_write, 1)
                    os.dup2(stderr_write, 2)
                    for descriptor in (
                        stdout_read,
                        stdout_write,
                        stderr_read,
                        stderr_write,
                        master,
                        slave,
                    ):
                        if descriptor > 2:
                            os.close(descriptor)
                    os.execve(arguments[0], arguments, env)
                except BaseException:
                    os._exit(127)
            os.close(slave)
        else:
            pid, master = pty.fork()
            if pid == 0:
                try:
                    if terminal_context == "background":
                        ready_read, ready_write = os.pipe()
                        holder = os.fork()
                        if holder == 0:
                            os.setpgid(0, 0)
                            os.write(ready_write, b"1")
                            os.close(ready_read)
                            os.close(ready_write)
                            for descriptor in (
                                stdout_read,
                                stdout_write,
                                stderr_read,
                                stderr_write,
                            ):
                                os.close(descriptor)
                            while True:
                                time.sleep(60)
                        os.close(ready_write)
                        os.read(ready_read, 1)
                        os.close(ready_read)
                        holder_file.write_text(str(holder))
                        os.tcsetpgrp(0, holder)
                    os.dup2(stdout_write, 1)
                    os.dup2(stderr_write, 2)
                    for descriptor in (
                        stdout_read,
                        stdout_write,
                        stderr_read,
                        stderr_write,
                    ):
                        if descriptor > 2:
                            os.close(descriptor)
                    os.execve(arguments[0], arguments, env)
                except BaseException:
                    os._exit(127)
        os.close(stdout_write)
        os.close(stderr_write)
        process = ForkedTerminalProcess(pid, arguments, stdout_read, stderr_read)
        try:
            stdout, stderr = self.interact_inspect_driver(
                process,
                master,
                answers=answers,
                answer_factory=answer_factory,
                eof_after_run_id=eof_after_run_id,
                signal_after=signal_after,
                terminal_masters=[master],
                timeout=timeout,
            )
        finally:
            self.stop_inspect_process(process)
            for stream in (process.stdout, process.stderr):
                if stream is not None:
                    stream.close()
            try:
                os.close(master)
            except OSError:
                pass
            self.stop_background_holder(holder_file)
            wait_for_owned_writers(run_root)
        self.assert_driver_used_only_fakes(temporary, counters)
        result = subprocess.CompletedProcess(
            process.args, process.returncode, stdout, stderr
        )
        result.counters = counters  # type: ignore[attr-defined]
        return result

    @staticmethod
    def stop_inspect_process(process: ForkedTerminalProcess) -> None:
        """Terminate an owned inspect driver and wait for its process group."""
        if process.poll() is not None:
            return
        try:
            os.killpg(process.pid, signal.SIGTERM)
            os.killpg(process.pid, signal.SIGCONT)
        except OSError:
            pass
        try:
            process.wait(timeout=10)
            return
        except subprocess.TimeoutExpired:
            pass
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except OSError:
            process.kill()
        process.wait(timeout=10)

    @staticmethod
    def stop_background_holder(holder_file: Path) -> None:
        if not holder_file.exists():
            return
        try:
            holder = int(holder_file.read_text())
        except ValueError:
            return
        for _ in range(100):
            try:
                os.kill(holder, 0)
            except ProcessLookupError:
                return
            time.sleep(0.02)
        try:
            os.kill(holder, signal.SIGKILL)
        except ProcessLookupError:
            pass

    def interact_inspect_driver(
        self,
        process: ForkedTerminalProcess,
        master: int,
        *,
        answers: list[str] | None,
        answer_factory: Callable[[str], list[str]] | None,
        eof_after_run_id: bool,
        signal_after: str | None,
        terminal_masters: list[int] | None = None,
        timeout: float = 180.0,
    ) -> tuple[str, str]:
        """Drain the driver's pipes and answer only after this run's id exists."""
        stdout_data = bytearray()
        stderr_data = bytearray()
        buffers = {process.stdout.fileno(): stdout_data, process.stderr.fileno(): stderr_data}
        open_fds = set(buffers)
        for descriptor in open_fds:
            os.set_blocking(descriptor, False)
        answered = False
        eof_sent = False
        signalled = False
        deadline = time.monotonic() + timeout
        try:
            while open_fds:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise AssertionError("inspect driver did not finish before its deadline")
                ready, _, _ = select.select(list(open_fds), [], [], min(0.1, remaining))
                for descriptor in ready:
                    chunk = os.read(descriptor, 65536)
                    if chunk:
                        buffers[descriptor].extend(chunk)
                    else:
                        open_fds.remove(descriptor)
                output = (stdout_data + stderr_data).decode(errors="replace")
                if not answered and "run-id=" in output:
                    pending = answers
                    if answer_factory is not None:
                        pending = answer_factory(output)
                    if pending is not None:
                        os.write(
                            master,
                            "".join(f"{answer}\n" for answer in pending).encode(),
                        )
                        answered = True
                    if eof_after_run_id and not eof_sent:
                        # A terminal EOF is a real Ctrl-D (VEOF), not a closed PTY:
                        # closing the master would signal the session instead.
                        os.write(master, b"\x04")
                        eof_sent = True
                if (
                    signal_after is not None
                    and not signalled
                    and signal_after in output
                ):
                    process.send_signal(signal.SIGTERM)
                    signalled = True
            # A session leader can remain in exit until its controlling PTY
            # master is closed. Close every test-owned terminal before reaping.
            for descriptor in terminal_masters or ():
                try:
                    os.close(descriptor)
                except OSError:
                    pass
            process.wait(timeout=30)
        except Exception:
            self.stop_inspect_process(process)
            raise
        return stdout_data.decode(errors="replace"), stderr_data.decode(errors="replace")

    def test_driver_sandbox_denies_an_executed_real_binary(self) -> None:
        # Guard for the boundary used by run_driver. It probes a harmless binary so
        # the guard itself never reaches a service, signing or authentication tool.
        with tempfile.TemporaryDirectory() as temporary:
            profile = Path(temporary) / "profile.sb"
            profile.write_text('(version 1)\n(allow default)\n(deny process-exec (literal "/usr/bin/true"))\n')
            result = subprocess.run(
                ["/usr/bin/sandbox-exec", "-f", str(profile), "/usr/bin/true"],
                capture_output=True, text=True, timeout=30,
            )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not permitted", result.stderr)

    def test_driver_sandbox_covers_every_resolved_sensitive_tool(self) -> None:
        # The deny list must name the executable a bare command actually resolves to
        # after main narrows PATH. Resolution is a filesystem lookup only; the real
        # sensitive tools are never executed. Containment is demonstrated with
        # harmless copies of /usr/bin/true, never by probing those tools.
        sensitive = sensitive_executable_paths()
        self.assertIn("/bin/launchctl", sensitive)
        self.assertNotIn("/usr/bin/launchctl", sensitive)
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            result = self.run_driver("versioned", root)
            profile = (root / "driver-profile.sb").read_text()
            # A symlinked alias is included alongside its canonical target.
            alias_root = root / "alias-lookup"
            alias_root.mkdir()
            target = alias_root / "true-target"
            shutil.copyfile("/usr/bin/true", target)
            target.chmod(0o755)
            alias = alias_root / "launchctl"
            alias.symlink_to(target)
            resolved_alias = sensitive_executable_paths(
                names=("launchctl",), search_path=str(alias_root)
            )
            surrogates = []
            surrogate_profile = root / "surrogate-profile.sb"
            surrogate_profile.write_text(
                driver_sandbox_profile(
                    tuple(
                        str(path)
                        for path in (
                            root / "surrogates" / f"{index}-{Path(denied).name}"
                            for index, denied in enumerate(sensitive)
                        )
                    )
                )
            )
            for index, denied in enumerate(sensitive):
                surrogate = root / "surrogates" / f"{index}-{Path(denied).name}"
                surrogate.parent.mkdir(exist_ok=True)
                shutil.copyfile("/usr/bin/true", surrogate)
                surrogate.chmod(0o755)
                surrogates.append(surrogate)
            control = subprocess.run(
                [str(surrogates[0])], capture_output=True, text=True, timeout=30
            )
            denied_results = [
                subprocess.run(
                    ["/usr/bin/sandbox-exec", "-f", str(surrogate_profile), str(surrogate)],
                    capture_output=True, text=True, timeout=30,
                )
                for surrogate in surrogates
            ]
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(profile, driver_sandbox_profile(sensitive))
        self.assertIn(str(alias), resolved_alias)
        self.assertIn(str(target.resolve()), resolved_alias)
        missing = [path for path in sensitive if f'(literal "{path}")' not in profile]
        self.assertEqual(missing, [], f"sensitive paths are not denied: {missing}")
        self.assertEqual(control.returncode, 0, control.stderr)
        for surrogate, denied_result in zip(surrogates, denied_results):
            self.assertNotEqual(
                denied_result.returncode, 0, f"surrogate was not denied: {surrogate}"
            )
            self.assertIn("not permitted", denied_result.stderr)

    def sfltool_invocations(self, result: subprocess.CompletedProcess[str]) -> list[str]:
        counters = result.counters  # type: ignore[attr-defined]
        log = counters / "sfltool-invocations"
        return log.read_text().splitlines() if log.exists() else []

    def fake(self, fakebin: Path, name: str, body: str) -> Path:
        path = fakebin / name
        path.write_text("#!/bin/bash\n" + textwrap.dedent(body))
        path.chmod(0o755)
        return path

    def assert_no_sensitive_attempt(self, temporary: Path) -> None:
        log = temporary / "attempted-tools"
        attempted = log.read_text() if log.exists() else ""
        self.assertEqual(attempted, "", f"a sensitive tool was invoked:\n{attempted}")

    def test_sourcing_keeps_the_fake_only_path(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            result = self.run_harness(
                """
                printf 'source-python=%s\\n' "$python_bin"
                command -v codesign >/dev/null && printf 'reachable=codesign\\n'
                """,
                root,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn(f"path={root / 'bin'}\n", result.stdout)
            # The sensitive variables point at the fail-fast fakes, not /usr/bin.
            # python_bin stays a real interpreter: it runs the harness's own inline
            # scripts, and product code is executed by explicit absolute paths.
            self.assertIn("source-python=/usr/bin/python3", result.stdout)
            self.assertIn("reachable=codesign", result.stdout)
            self.assert_no_sensitive_attempt(root)

    def test_default_launchctl_resolves_to_the_existing_executable(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            result = self.run_harness(
                """
                printf 'source-launchctl=%s\\n' "$launchctl_bin"
                """,
                root,
                default_launchctl=True,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        # Inspect the default and filesystem metadata only; the real launchctl is
        # never executed. This is the executable a bare lookup would resolve after
        # main narrows PATH.
        self.assertIn("source-launchctl=/bin/launchctl\n", result.stdout)
        resolved = sensitive_executable_paths(names=("launchctl",))
        self.assertTrue(resolved)
        self.assertEqual(resolved[0], "/bin/launchctl")
        self.assertTrue(Path(resolved[0]).is_file())
        self.assertTrue(os.access(resolved[0], os.X_OK))
        self.assert_no_sensitive_attempt(root)

    def test_inspect_login_items_rejects_legacy_layout_before_sensitive_work(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            result = self.run_driver("legacy", root, inspect=True)
            attempted = root / "attempted-tools"
            attempted_tools = attempted.read_text() if attempted.exists() else ""
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("--inspect-login-items", result.stderr)
        self.assertIn("--layout versioned", result.stderr)
        self.assertEqual(attempted_tools, "", "a sensitive tool ran before refusal")

    def test_inspect_login_items_requires_an_interactive_terminal_before_sensitive_work(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            result = self.run_driver("versioned", root, inspect=True)
            attempted = root / "attempted-tools"
            attempted_tools = attempted.read_text() if attempted.exists() else ""
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("interactive", result.stderr)
        self.assertEqual(attempted_tools, "", "a sensitive tool ran before refusal")

    def test_inspect_login_items_requires_a_foreground_controlling_terminal(self) -> None:
        # A PTY alone is not enough: stdin must be the controlling terminal and this
        # process group must be its foreground group. Each case must fail before the
        # first sensitive command.
        for context in ("unattached", "background"):
            with self.subTest(context=context), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary).resolve()
                result = self.run_inspect_driver(
                    root,
                    terminal_context=context,
                    eof_after_run_id=True,
                    signal_after="run-id=",
                    timeout=15,
                )
                attempted = root / "attempted-tools"
                attempted_tools = attempted.read_text() if attempted.exists() else ""
            self.assertEqual(
                result.returncode, 2, f"{context}: {result.stdout}{result.stderr}"
            )
            self.assertIn("foreground", result.stderr)
            self.assertIn("controlling terminal", result.stderr)
            self.assertEqual(attempted_tools, "", f"{context}: a sensitive tool ran")

    def test_terminal_context_rejects_a_different_terminal(self) -> None:
        # A real controlling PTY with stdin redirected from a second PTY is not the
        # foreground controlling terminal even though stdin is a TTY.
        stdin_master, stdin_slave = pty.openpty()
        pid, master = pty.fork()
        if pid == 0:
            try:
                os.dup2(stdin_slave, 0)
                os.execv(
                    "/bin/bash",
                    [
                        "/bin/bash",
                        "-c",
                        'source "$1" >/dev/null 2>&1; '
                        "if ! type foreground_terminal_context >/dev/null 2>&1; "
                        "then echo missing; "
                        "elif foreground_terminal_context; "
                        "then echo accepted; else echo refused; fi",
                        "offline-terminal",
                        str(SCRIPT),
                    ],
                )
            except BaseException:
                os._exit(127)
        os.close(stdin_slave)
        output = bytearray()
        deadline = time.monotonic() + 10
        try:
            while b"refused" not in output and b"accepted" not in output:
                self.assertLess(
                    time.monotonic(), deadline, "terminal helper did not answer"
                )
                ready, _, _ = select.select([master], [], [], 0.1)
                if ready:
                    try:
                        chunk = os.read(master, 4096)
                    except OSError:
                        chunk = b""
                    output.extend(chunk)
                    if not chunk:
                        break
        finally:
            os.close(master)
            os.close(stdin_master)
            os.waitpid(pid, 0)
        self.assertIn(b"refused", output, output.decode(errors="replace"))
        self.assertNotIn(b"accepted", output)

    def test_helpers_reach_only_fakes_and_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            result = self.run_harness(
                """
                service_record_count org.muxhaven.test.hostlayout.run.host
                printf 'records-exit=%s\\n' "$?"
                launchd_services >/dev/null
                printf 'launchd-exit=%s\\n' "$?"
                job_state org.muxhaven.test.hostlayout.run.host >/dev/null
                printf 'job-exit=%s\\n' "$?"
                process_state hostlayout-fixture >/dev/null
                printf 'process-exit=%s\\n' "$?"
                """,
                root,
            )
            attempts = (root / "attempted-tools").read_text()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("records-exit=1", result.stdout)
        self.assertIn("launchd-exit=1", result.stdout)
        self.assertIn("job-exit=1", result.stdout)
        self.assertIn("process-exit=1", result.stdout)
        # Only the fail-fast fakes answered, and each sensitive surface was hit.
        for name in ("sfltool", "launchctl", "pgrep"):
            self.assertIn(f"/{name} ", attempts)
        self.assertNotIn("/usr/bin/sfltool", attempts)

    def test_namespace_relation_checks_both_bundles(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            fakebin = Path(temporary) / "bin"
            build_fakebin(fakebin)
            result = self.run_harness(
                """
                namespace=org.muxhaven.test.hostlayout.run
                a_bundle=$namespace.runtime.a
                b_bundle=$namespace.runtime.b
                printf 'both=%s\\n' "$(namespace_relation)"
                b_bundle=org.example.foreign
                printf 'foreign=%s\\n' "$(namespace_relation)"
                """,
                Path(temporary),
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("both=shared", result.stdout)
        self.assertIn("foreign=foreign", result.stdout)

    def test_cleanup_unregisters_attempted_registration_without_job(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            preserved = root / "preserved"
            executable = preserved / "A.app/Contents/MacOS/hostlayout-fixture"
            executable.parent.mkdir(parents=True)
            self.fake(
                fakebin,
                "fixture",
                """
                printf '%s\\n' "$*" >> "$FAKE_INVOCATION_LOG"
                printf 'result=already-unregistered\\nstatus-after=not-registered\\n'
                exit 0
                """,
            )
            executable.write_text((fakebin / "fixture").read_text())
            executable.chmod(0o755)
            self.fake(fakebin, "launchctl", "exit 113\n")
            self.fake(fakebin, "sfltool", "exit 0\n")
            invocation_log = root / "invoked"
            result = self.run_harness(
                f"""
                export FAKE_INVOCATION_LOG={invocation_log}
                root={root}
                preserved={preserved}
                a_exe={root}/desktop/Contents/Runtimes/A.app/Contents/MacOS/hostlayout-fixture
                a_label=org.muxhaven.test.hostlayout.run.host.a
                a_plist=org.muxhaven.test.hostlayout.run.host.a.plist
                launchctl_bin={fakebin / "launchctl"}
                sfltool_bin={fakebin / "sfltool"}
                a_registration_attempted=1
                unregister_attempt a
                printf 'attempt-exit=%s\\n' "$?"
                """,
                root,
            )
            invoked = invocation_log.read_text() if invocation_log.exists() else ""
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("attempt-exit=0", result.stdout)
        self.assertIn("unregister --plist-name", invoked)

    def test_cleanup_reports_an_unresolved_unregister(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            preserved = root / "preserved"
            executable = preserved / "A.app/Contents/MacOS/hostlayout-fixture"
            executable.parent.mkdir(parents=True)
            self.fake(fakebin, "fixture", "exit 4\n")
            executable.write_text((fakebin / "fixture").read_text())
            executable.chmod(0o755)
            self.fake(fakebin, "launchctl", "exit 113\n")
            self.fake(fakebin, "sfltool", "exit 0\n")
            result = self.run_harness(
                f"""
                root={root}
                preserved={preserved}
                a_exe={root}/desktop/Contents/Runtimes/A.app/Contents/MacOS/hostlayout-fixture
                a_label=org.muxhaven.test.hostlayout.run.host.a
                a_plist=org.muxhaven.test.hostlayout.run.host.a.plist
                launchctl_bin={fakebin / "launchctl"}
                sfltool_bin={fakebin / "sfltool"}
                a_registration_attempted=1
                unregister_attempt a
                printf 'attempt-exit=%s\\n' "$?"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("attempt-exit=1", result.stdout)

    def test_inventory_failure_is_not_absence(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            self.fake(fakebin, "sfltool", "exit 7\n")
            self.fake(fakebin, "launchctl", "exit 9\n")
            result = self.run_harness(
                f"""
                sfltool_bin={fakebin / "sfltool"}
                launchctl_bin={fakebin / "launchctl"}
                service_record_count some.label
                printf 'record-count-exit=%s\\n' "$?"
                launchd_services >/dev/null
                printf 'launchd-exit=%s\\n' "$?"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("unknown\nrecord-count-exit=1", result.stdout)
        self.assertIn("launchd-exit=1", result.stdout)

    def test_unrecognised_successful_inventory_is_unknown(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            # Success with empty or unfamiliar output must not read as absence.
            self.fake(fakebin, "sfltool-empty", "exit 0\n")
            self.fake(fakebin, "sfltool-noise", "printf 'nothing useful here\\n'\n")
            self.fake(fakebin, "launchctl-empty", "exit 0\n")
            self.fake(fakebin, "launchctl-noise", "printf 'Subsystem: gui\\n' 'services = {\\n' 'x\\n'\n")
            result = self.run_harness(
                f"""
                sfltool_bin={fakebin / "sfltool-empty"}
                service_record_count org.muxhaven.test.hostlayout.run.host
                printf 'empty-records-exit=%s\\n' "$?"
                sfltool_bin={fakebin / "sfltool-noise"}
                service_record_count org.muxhaven.test.hostlayout.run.host
                printf 'noise-records-exit=%s\\n' "$?"
                btm_dump >/dev/null
                printf 'noise-dump-exit=%s\\n' "$?"
                launchctl_bin={fakebin / "launchctl-empty"}
                launchd_services >/dev/null
                printf 'empty-launchd-exit=%s\\n' "$?"
                launchctl_bin={fakebin / "launchctl-noise"}
                launchd_services >/dev/null
                printf 'partial-launchd-exit=%s\\n' "$?"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for expectation in (
            "unknown\nempty-records-exit=1",
            "unknown\nnoise-records-exit=1",
            "noise-dump-exit=1",
            "empty-launchd-exit=1",
            "partial-launchd-exit=1",
        ):
            self.assertIn(expectation, result.stdout)

    def test_recognised_inventory_uses_literal_identifiers(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            dump = root / "dumpbtm"
            dump.write_text(
                native_dump(
                    [
                        (
                            -2,
                            [
                                native_item(1, "Unknown Developer"),
                                native_item(2, "opaque identifier with spaces"),
                            ],
                        ),
                        (0, [native_item(1, "2.unprefixed.opaque")]),
                        (
                            os.geteuid(),
                            [
                                native_item(
                                    1,
                                    "8.org.muxhaven.test.hostlayout.run.host.a",
                                    parent="2.org.muxhaven.test.hostlayout.run.runtime.a",
                                ),
                                native_item(
                                    2, "8.org.muxhaven.test.hostlayout.run.hostXa"
                                ),
                                native_item(3, "Unknown Developer"),
                                native_item(4, "opaque own identifier with spaces"),
                            ],
                        ),
                    ]
                )
            )
            services = root / "launchctl"
            services.write_text(
                textwrap.dedent(
                    """
                    gui/501 = {
                    \tservices = {
                    \t\t4211    -    org.muxhaven.test.hostlayout.run.host.a
                    \t}
                    }
                    """
                )
            )
            self.fake(fakebin, "sfltool-dump", f"cat {dump}\n")
            self.fake(fakebin, "launchctl-services", f"cat {services}\n")
            result = self.run_harness(
                f"""
                sfltool_bin={fakebin / "sfltool-dump"}
                launchctl_bin={fakebin / "launchctl-services"}
                dump=$(btm_dump)
                printf 'dump-exit=%s\\n' "$?"
                identifiers=$(printf '%s\\n' "$dump" | btm_identifiers)
                printf 'identifier-count=%s\\n' "$(printf '%s\\n' "$identifiers" | awk 'NF {{ n++ }} END {{ print n + 0 }}')"
                service_record_count org.muxhaven.test.hostlayout.run.host.a
                printf 'exact-exit=%s\\n' "$?"
                service_record_count org.muxhaven.test.hostlayout.run.host
                printf 'prefix-exit=%s\\n' "$?"
                btm_in_namespace org.muxhaven.test.hostlayout "$dump"
                printf 'namespace-exit=%s\\n' "$?"
                btm_in_namespace org.muxhaven.test.hostlayoutX "$dump"
                printf 'lookalike-namespace-exit=%s\\n' "$?"
                printf 'services=%s\\n' "$(launchd_services)"
                printf 'services-exit=%s\\n' "$?"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("dump-exit=0", result.stdout)
        # Only the current UID section is emitted; the three opaque records in the
        # other sections are structurally valid but unrelated.
        self.assertIn("identifier-count=4", result.stdout)
        self.assertIn("1\nexact-exit=0", result.stdout)
        # `.` in the requested label is literal, so the wildcard look-alike is not
        # a match and a namespace prefix is not an exact label.
        self.assertIn("0\nprefix-exit=0", result.stdout)
        self.assertIn("namespace-exit=0", result.stdout)
        self.assertIn("lookalike-namespace-exit=1", result.stdout)
        self.assertIn("services=org.muxhaven.test.hostlayout.run.host.a", result.stdout)
        self.assertIn("services-exit=0", result.stdout)

    def test_btm_native_inventory_queries_only_the_current_uid(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            dump = root / "dumpbtm"
            # The current user has a non-empty but unrelated inventory. Exact
            # fixture-shaped identifiers in other per-UID sections are not this
            # user's ownership evidence and must not grant zero-record absence.
            dump.write_text(
                native_dump(
                    [
                        (
                            -2,
                            [
                                native_item(
                                    1,
                                    "8.org.muxhaven.test.hostlayout.run.host.a",
                                )
                            ],
                        ),
                        (
                            0,
                            [
                                native_item(
                                    1,
                                    "8.org.muxhaven.test.hostlayout.run.host.a",
                                ),
                                native_item(2, "Unknown Developer"),
                            ],
                        ),
                        (os.geteuid(), [native_item(1, "8.org.example.unrelated-own")]),
                    ]
                )
            )
            self.fake(fakebin, "sfltool-dump", f"cat {dump}\n")
            result = self.run_harness(
                f"""
                sfltool_bin={fakebin / "sfltool-dump"}
                service_record_count org.muxhaven.test.hostlayout.run.host.a
                printf 'count-exit=%s\\n' "$?"
                dump=$(btm_dump)
                printf 'dump-exit=%s\\n' "$?"
                btm_in_namespace org.muxhaven.test.hostlayout "$dump"
                printf 'namespace-exit=%s\\n' "$?"
                block=$(btm_agent_block_in_snapshot org.muxhaven.test.hostlayout.run.host.a "$dump")
                printf 'block=[%s] block-exit=%s\\n' "$block" "$?"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("0\ncount-exit=0", result.stdout)
        self.assertIn("dump-exit=0", result.stdout)
        self.assertIn("namespace-exit=1", result.stdout)
        self.assertIn("block=[] block-exit=0", result.stdout)

    def test_btm_inventory_requires_complete_records_and_identifiers(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            own_uid = os.geteuid()
            complete = root / "complete"
            complete.write_text(
                native_dump(
                    [
                        (-2, [native_item(1, "Unknown Developer")]),
                        (
                            own_uid,
                            [
                                native_item(
                                    1,
                                    "8.org.muxhaven.test.hostlayout.run.host.a",
                                    parent="2.org.muxhaven.test.hostlayout.run.runtime.a",
                                ),
                                native_item(2, "8.org.example.unrelated"),
                                native_item(3, "opaque own identifier with spaces"),
                            ],
                        ),
                    ]
                )
            )
            missing = root / "missing"
            missing.write_text(
                native_dump([(own_uid, [native_item(1, None)])])
            )
            duplicate = root / "duplicate"
            duplicate.write_text(
                native_dump(
                    [
                        (
                            own_uid,
                            [
                                native_item(
                                    1,
                                    "8.org.muxhaven.test.hostlayout.run.host.a",
                                    extra="                 Identifier: 8.org.example.duplicate",
                                )
                            ],
                        )
                    ]
                )
            )
            for name, path in (
                ("complete", complete),
                ("missing", missing),
                ("duplicate", duplicate),
            ):
                self.fake(fakebin, f"sfltool-{name}", f"cat {path}\n")
            result = self.run_harness(
                f"""
                sfltool_bin={fakebin / "sfltool-complete"}
                dump=$(btm_dump)
                btm_in_namespace org.muxhaven.test.hostlayout.run.host "$dump"
                printf 'complete-match=%s\\n' "$?"
                btm_in_namespace org.muxhaven.test.other "$dump"
                printf 'complete-other=%s\\n' "$?"
                service_record_count org.muxhaven.test.hostlayout.run.host.a
                printf 'complete-count=%s\\n' "$?"
                service_record_count org.muxhaven.test.other
                printf 'complete-zero=%s\\n' "$?"
                sfltool_bin={fakebin / "sfltool-missing"}
                dump=$(btm_dump)
                btm_in_namespace org.muxhaven.test.hostlayout.run.host "$dump"
                printf 'missing-match=%s\\n' "$?"
                service_record_count org.muxhaven.test.hostlayout.run.host.a
                printf 'missing-count=%s\\n' "$?"
                service_record_count org.muxhaven.test.other
                printf 'missing-zero=%s\\n' "$?"
                sfltool_bin={fakebin / "sfltool-duplicate"}
                dump=$(btm_dump)
                btm_in_namespace org.muxhaven.test.hostlayout.run.host "$dump"
                printf 'duplicate-match=%s\\n' "$?"
                service_record_count org.muxhaven.test.hostlayout.run.host.a
                printf 'duplicate-count=%s\\n' "$?"
                service_record_count org.muxhaven.test.other
                printf 'duplicate-zero=%s\\n' "$?"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("complete-match=0", result.stdout)
        self.assertIn("complete-other=1", result.stdout)
        self.assertIn("1\ncomplete-count=0", result.stdout)
        self.assertIn("0\ncomplete-zero=0", result.stdout)
        # A record block without an Identifier and a duplicate Identifier are both
        # unknown inventories, never a valid no-match (exit 1).
        self.assertIn("missing-match=2", result.stdout)
        self.assertIn("unknown\nmissing-count=1", result.stdout)
        self.assertIn("unknown\nmissing-zero=1", result.stdout)
        self.assertIn("duplicate-match=2", result.stdout)
        self.assertIn("unknown\nduplicate-count=1", result.stdout)
        self.assertIn("unknown\nduplicate-zero=1", result.stdout)

    def test_btm_inventory_rejects_unrecognised_or_incomplete_native_structure(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            own_uid = os.geteuid()
            target = "8.org.muxhaven.test.hostlayout.run.host.a"
            fixtures = {
                # The previous invented shape is not a native inventory.
                "old-shape": (
                    "Records for 501: 1\n\nRecord #1:\n"
                    "    Identifier: 8.org.muxhaven.test.hostlayout.run.host.a\n"
                ),
                # An own section with Items: but no item blocks is not an observed
                # empty representation, so it is unknown rather than a count of 0.
                "empty-own-section": native_dump([(own_uid, [])]),
                # A different user's section cannot stand in for the current user.
                "no-own-section": native_dump([(-2, [native_item(1, target)])]),
                # A section without its Items: marker is incomplete.
                "no-items": native_section(own_uid, [native_item(1, target)], include_items=False),
                # A changed header is unrecognised, never silently ignored.
                "bad-header": native_section(
                    own_uid, [native_item(1, target)], header=" Records for 501: 1"
                ),
                # Skipped numbering and duplicate UID sections are malformed.
                "number-gap": native_dump([(own_uid, [native_item(2, target)])]),
                "duplicate-section": native_dump(
                    [(own_uid, [native_item(1, target)])]
                    + [(own_uid, [native_item(1, "8.org.example.other")])]
                ),
                # An empty Identifier value is not a valid opaque identifier.
                "empty-identifier": native_dump([(own_uid, [native_item(1, "")])]),
                # A duplicate Parent Identifier field is malformed even though the
                # value itself is opaque.
                "duplicate-parent": native_dump(
                    [
                        (
                            own_uid,
                            [
                                native_item(
                                    1,
                                    target,
                                    parent="2.org.muxhaven.test.hostlayout.run.runtime.a",
                                    extra="    Parent Identifier: 2.org.example.duplicate",
                                )
                            ],
                        )
                    ]
                ),
            }
            for name, text in fixtures.items():
                (root / name).write_text(text)
                self.fake(fakebin, f"sfltool-{name}", f"cat {root / name}\n")
            result = self.run_harness(
                "\n".join(
                    f"""
                    sfltool_bin={fakebin / f"sfltool-{name}"}
                    service_record_count {target}
                    printf '{name}-count=%s\\n' "$?"
                    dump=$(btm_dump)
                    btm_in_namespace org.muxhaven.test.hostlayout "$dump"
                    printf '{name}-match=%s\\n' "$?"
                    """
                    for name in fixtures
                ),
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for name in fixtures:
            self.assertIn(f"unknown\n{name}-count=1", result.stdout)
            self.assertIn(f"{name}-match=2", result.stdout)

    def test_btm_item_boundary_cut_can_be_accepted_and_omit_records(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            own_uid = os.geteuid()
            full = native_dump(
                [
                    (-2, [native_item(1, "Unknown Developer")]),
                    (
                        own_uid,
                        [
                            native_item(
                                1, "8.org.muxhaven.test.hostlayout.run.host.a"
                            ),
                            native_item(
                                2, "8.org.muxhaven.test.hostlayout.run.host.b"
                            ),
                        ],
                    ),
                ]
            )
            # A prefix that ends exactly after item 1's complete block is
            # structurally indistinguishable from a shorter complete dump. The
            # native header declares no total, so shape validation cannot prove
            # that later item blocks are absent; this test records that limit.
            self.assertEqual(full.count(" #2:"), 1)
            cut = full[: full.index(" #2:")]
            (root / "full").write_text(full)
            (root / "cut").write_text(cut)
            self.fake(fakebin, "sfltool-full", f"cat {root / 'full'}\n")
            self.fake(fakebin, "sfltool-cut", f"cat {root / 'cut'}\n")
            result = self.run_harness(
                f"""
                sfltool_bin={fakebin / "sfltool-full"}
                dump=$(btm_dump)
                printf 'full-dump-exit=%s\\n' "$?"
                service_record_count org.muxhaven.test.hostlayout.run.host.a
                printf 'full-a-count=%s\\n' "$?"
                service_record_count org.muxhaven.test.hostlayout.run.host.b
                printf 'full-b-count=%s\\n' "$?"
                sfltool_bin={fakebin / "sfltool-cut"}
                dump=$(btm_dump)
                printf 'cut-dump-exit=%s\\n' "$?"
                service_record_count org.muxhaven.test.hostlayout.run.host.a
                printf 'cut-a-count=%s\\n' "$?"
                service_record_count org.muxhaven.test.hostlayout.run.host.b
                printf 'cut-b-count=%s\\n' "$?"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("full-dump-exit=0", result.stdout)
        self.assertIn("cut-dump-exit=0", result.stdout)
        self.assertIn("1\nfull-a-count=0", result.stdout)
        self.assertIn("1\nfull-b-count=0", result.stdout)
        self.assertIn("1\ncut-a-count=0", result.stdout)
        # The cut is accepted and B reads as zero: this is a documented
        # limitation of shape-only completeness, not an absence guarantee.
        self.assertIn("0\ncut-b-count=0", result.stdout)

    def test_btm_agent_block_extracts_one_complete_record(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            dump = root / "dumpbtm"
            dump.write_text(
                native_dump(
                    [
                        (-2, [native_item(1, "Unknown Developer")]),
                        (
                            os.geteuid(),
                            [
                                native_item(
                                    1,
                                    "8.org.muxhaven.test.hostlayout.run.host.a",
                                    parent="2.org.muxhaven.test.hostlayout.run.runtime.a",
                                ),
                                native_item(
                                    2,
                                    "8.org.muxhaven.test.hostlayout.run.host.b",
                                    parent="2.org.muxhaven.test.hostlayout.run.runtime.b",
                                ),
                                native_item(3, "opaque own identifier with spaces"),
                            ],
                        ),
                    ]
                )
            )
            counter = root / "dump-calls"
            # One reader answers the single observation. Every later count/record
            # helper in this test must consume that snapshot, never invoke sfltool.
            self.fake(
                fakebin,
                "sfltool-dump",
                f"printf 'x' >> {counter}\ncat {dump}\n",
            )
            result = self.run_harness(
                f"""
                sfltool_bin={fakebin / "sfltool-dump"}
                take_record_snapshot snapshot || exit 1
                btm_agent_block_in_snapshot org.muxhaven.test.hostlayout.run.host.a "$snapshot"
                printf 'block-exit=%s\\n' "$?"
                absent=$(btm_agent_block_in_snapshot org.muxhaven.test.hostlayout.run.host.absent "$snapshot")
                printf 'absent-block=[%s] absent-exit=%s\\n' "$absent" "$?"
                record_count_in_snapshot org.muxhaven.test.hostlayout.run.host.b "$snapshot" >/dev/null
                btm_in_namespace org.muxhaven.test.hostlayout.run.host "$snapshot" >/dev/null
                printf 'dump-calls=%s\\n' "$(wc -c < {counter} | tr -d ' ')"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("block-exit=0", result.stdout)
        self.assertIn("Identifier: 8.org.muxhaven.test.hostlayout.run.host.a", result.stdout)
        self.assertIn("Type: agent", result.stdout)
        self.assertNotIn("host.b", result.stdout)
        # A validated inventory without this label is a valid empty result, not a
        # malformed inventory.
        self.assertIn("absent-block=[] absent-exit=0", result.stdout)
        # Replaying the snapshot must not issue a fresh sensitive inventory.
        self.assertIn("dump-calls=1", result.stdout)

    def test_launchd_services_drains_a_large_post_footer_body(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            labels = [
                f"com.example.synthetic.service.{index:03d}" for index in range(100)
            ]
            # Above the 65,536-byte pipe capacity measured on this host, so an
            # early consumer exit deterministically leaves unread input.
            tail = "".join(
                f"\tcom.example.synthetic.tail.{index:06d} = {('x' * 96)}\n"
                for index in range(12000)
            )
            table = "\n".join(
                ["gui/501 = {", "\tservices = {"]
                + [
                    f"\t\t{4200 + index}    -    {label}"
                    for index, label in enumerate(labels)
                ]
                + ["\t}", "}"]
            )
            (root / "launchd-large").write_text(table + "\n" + tail)
            # A blank entry line is malformed even with a valid footer. The large
            # tail must not turn that into success or hide it behind a SIGPIPE.
            malformed = "\n".join(
                [
                    "gui/501 = {",
                    "\tservices = {",
                    "\t\t4211    -    com.example.synthetic.malformed",
                    "",
                    "\t}",
                    "}",
                ]
            )
            (root / "launchd-malformed").write_text(malformed + "\n" + tail)
            self.fake(
                fakebin, "launchctl-large", f"cat {root / 'launchd-large'}\n"
            )
            self.fake(
                fakebin,
                "launchctl-malformed",
                f"cat {root / 'launchd-malformed'}\n",
            )
            result = self.run_harness(
                f"""
                printf 'pipefail=%s\\n' "$(set -o | awk '$1 == "pipefail" {{ print $2 }}')"
                launchctl_bin={fakebin / "launchctl-large"}
                services=$(launchd_services)
                printf 'large-exit=%s\\n' "$?"
                printf 'large-count=%s\\n' "$(printf '%s\\n' "$services" | awk 'NF {{ n++ }} END {{ print n + 0 }}')"
                printf 'large-first=%s\\n' "$(printf '%s\\n' "$services" | sed -n '1p')"
                printf 'large-last=%s\\n' "$(printf '%s\\n' "$services" | tail -1)"
                printf 'tail-label-count=%s\\n' "$(printf '%s\\n' "$services" | awk 'index($0, "com.example.synthetic.tail.") {{ n++ }} END {{ print n + 0 }}')"
                launchctl_bin={fakebin / "launchctl-malformed"}
                launchd_services >/dev/null
                printf 'malformed-exit=%s\\n' "$?"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("pipefail=on", result.stdout)
        self.assertIn("large-exit=0", result.stdout)
        self.assertIn("large-count=100", result.stdout)
        self.assertIn("large-first=com.example.synthetic.service.000", result.stdout)
        self.assertIn("large-last=com.example.synthetic.service.099", result.stdout)
        self.assertIn("tail-label-count=0", result.stdout)
        self.assertIn("malformed-exit=1", result.stdout)

    def test_stream_in_namespace_drains_a_large_pre_existing_list(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            member = "org.muxhaven.test.hostlayout.run.host.a"

            def service_stream(match: int | None) -> str:
                lines = []
                for index in range(1200):
                    if index == match:
                        lines.append(member)
                    else:
                        # Long unrelated labels put the stream well above the pipe
                        # capacity while keeping each match position cheap to find.
                        lines.append(
                            f"com.example.synthetic.service.{index:05d}."
                            + "x" * 940
                        )
                return "\n".join(lines) + "\n"

            (root / "member-first").write_text(service_stream(0))
            (root / "member-middle").write_text(service_stream(600))
            (root / "no-member").write_text(service_stream(None))
            result = self.run_harness(
                f"""
                printf 'pipefail=%s\\n' "$(set -o | awk '$1 == "pipefail" {{ print $2 }}')"
                services=$(cat {root / "member-first"})
                if printf '%s\\n' "$services" | stream_in_namespace org.muxhaven.test.hostlayout; then
                    printf 'first=present\\n'
                else
                    printf 'first=absent-or-failed status=%s\\n' "$?"
                fi
                services=$(cat {root / "member-middle"})
                if printf '%s\\n' "$services" | stream_in_namespace org.muxhaven.test.hostlayout; then
                    printf 'middle=present\\n'
                else
                    printf 'middle=absent-or-failed status=%s\\n' "$?"
                fi
                services=$(cat {root / "no-member"})
                if printf '%s\\n' "$services" | stream_in_namespace org.muxhaven.test.hostlayout; then
                    printf 'none=present\\n'
                else
                    printf 'none=absent-or-failed status=%s\\n' "$?"
                fi
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("pipefail=on", result.stdout)
        self.assertIn("first=present", result.stdout)
        self.assertIn("middle=present", result.stdout)
        self.assertIn("none=absent-or-failed status=1", result.stdout)

    def test_large_btm_snapshot_drains_after_the_first_current_uid_match(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            own_uid = os.geteuid()
            wanted = "8.org.muxhaven.test.hostlayout.run.host.a"
            items = [
                native_item(
                    1,
                    wanted,
                    parent="2.org.muxhaven.test.hostlayout.run.runtime.a",
                )
            ]
            for number in range(2, 6002):
                items.append(
                    native_item(
                        number,
                        f"8.com.example.synthetic.record.{number:05d}."
                        + "x" * 180,
                    )
                )
            dump_path = root / "dumpbtm-large"
            dump_path.write_text(
                native_dump(
                    [
                        (
                            -2,
                            [
                                native_item(
                                    1, "Unknown Developer"
                                )
                            ],
                        ),
                        (own_uid, items),
                    ]
                )
            )
            self.fake(fakebin, "sfltool-large", f"cat {dump_path}\n")
            result = self.run_harness(
                f"""
                printf 'pipefail=%s\\n' "$(set -o | awk '$1 == "pipefail" {{ print $2 }}')"
                sfltool_bin={fakebin / "sfltool-large"}
                dump=$(btm_dump)
                printf 'dump-exit=%s bytes=%s\\n' "$?" "${{#dump}}"
                btm_in_namespace org.muxhaven.test.hostlayout "$dump"
                printf 'namespace-exit=%s\\n' "$?"
                block=$(btm_agent_block_in_snapshot org.muxhaven.test.hostlayout.run.host.a "$dump")
                printf 'block-exit=%s\\n' "$?"
                printf 'block-wanted=%s\\n' "$(printf '%s\\n' "$block" | awk '$1 == "Identifier:" && $2 == "8.org.muxhaven.test.hostlayout.run.host.a" {{ n++ }} END {{ print n + 0 }}')"
                printf 'block-later=%s\\n' "$(printf '%s\\n' "$block" | awk 'index($0, "synthetic.record.00002") {{ n++ }} END {{ print n + 0 }}')"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("pipefail=on", result.stdout)
        self.assertIn("dump-exit=0", result.stdout)
        self.assertIn("namespace-exit=0", result.stdout)
        self.assertIn("block-exit=0", result.stdout)
        self.assertIn("block-wanted=1", result.stdout)
        self.assertIn("block-later=0", result.stdout)

    def test_marker_observation_budget_checks_identity_and_lifetime(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)

            def write_marker(
                path: Path,
                side: str,
                *,
                age: float = 0.0,
                host: str | None = None,
                raw: str | None = None,
                started_at: float | None = None,
            ) -> None:
                now = time.time()
                payload = {
                    "bundleID": f"bundle-{side}",
                    "generation": f"generation-{side}",
                    "hostID": host or f"host-{side}",
                    "label": f"label-{side}",
                    "pid": os.getpid(),
                    "seq": 1,
                    "startedAt": (
                        started_at if started_at is not None else now - age
                    ),
                    "updatedAt": now,
                }
                path.write_text(raw if raw is not None else json.dumps(payload))

            cases = {
                "fresh": (0.0, None, None, None),
                "aged": (50.0, None, None, None),
                "expired": (101.0, None, None, None),
                "future": (0.0, None, None, time.time() + 100),
                "foreign": (0.0, "foreign-host", None, None),
                "malformed": (0.0, None, "{not-json", None),
                "nan": (
                    0.0,
                    None,
                    '{"bundleID":"bundle-a","generation":"generation-a",'
                    '"hostID":"host-a","label":"label-a","pid":1,"seq":1,'
                    '"startedAt":NaN}',
                    None,
                ),
            }
            for name, (age, host, raw, started_at) in cases.items():
                write_marker(
                    root / f"{name}-a.json",
                    "a",
                    age=age,
                    host=host if host is not None else "host-a",
                    raw=raw,
                    started_at=started_at,
                )
                write_marker(
                    root / f"{name}-b.json",
                    "b",
                    age=age,
                    raw=None if name != "malformed" else "{not-json",
                    started_at=started_at,
                )
            result = self.run_harness(
                f"""
                for case in fresh aged expired future foreign malformed nan; do
                    output=$(marker_observation_budget {root}/"$case"-a.json {root}/"$case"-b.json bundle-a label-a host-a bundle-b label-b host-b)
                    printf '%s-exit=%s output=%s\\n' "$case" "$?" "$output"
                done
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        values: dict[str, tuple[int, str]] = {}
        for line in result.stdout.splitlines():
            if "-exit=" not in line or not line.startswith(
                ("fresh-", "aged-", "expired-", "future-", "foreign-", "malformed-", "nan-")
            ):
                continue
            name, rest = line.split("-exit=", 1)
            status, output = rest.split(" output=", 1)
            values[name] = (int(status), output)
        self.assertEqual(values["fresh"][0], 0)
        self.assertGreaterEqual(int(values["fresh"][1]), 58)
        self.assertLessEqual(int(values["fresh"][1]), 60)
        self.assertEqual(values["aged"][0], 0)
        self.assertGreaterEqual(int(values["aged"][1]), 48)
        self.assertLessEqual(int(values["aged"][1]), 50)
        self.assertEqual(values["expired"][0], 3)
        for name in ("future", "foreign", "malformed", "nan"):
            self.assertEqual(values[name][0], 1, f"{name}: {result.stdout}{result.stderr}")
        self.assertIn("fixture-lifetime", result.stderr)

    def test_observation_input_reports_eof_timeout_and_cancellation(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            eof_process, _ = self.start_harness(
                """
                observation_deadline=$((SECONDS + 10))
                if read_observation_line answer 'Observed A: '; then
                    printf 'accepted=%s\\n' "$answer"
                else
                    printf 'rejected\\n'
                fi
                """,
                root,
                stdin=subprocess.DEVNULL,
            )
            eof_stdout, eof_stderr = eof_process.communicate(timeout=20)
            for stream in (eof_process.stdout, eof_process.stderr):
                if stream is not None:
                    stream.close()
        self.assertEqual(eof_process.returncode, 0, eof_stdout + eof_stderr)
        self.assertIn("rejected", eof_stdout)
        self.assertIn("UI INPUT END", eof_stdout)

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            timeout_process, _ = self.start_harness(
                """
                observation_deadline=$((SECONDS + 1))
                if read_observation_line answer 'Observed A: '; then
                    printf 'accepted=%s\\n' "$answer"
                else
                    printf 'rejected\\n'
                fi
                """,
                root,
                stdin=subprocess.PIPE,
            )
            try:
                timeout_process.wait(timeout=20)
                timeout_stdout = timeout_process.stdout.read()
                timeout_stderr = timeout_process.stderr.read()
            finally:
                if timeout_process.stdin is not None:
                    timeout_process.stdin.close()
                for stream in (timeout_process.stdout, timeout_process.stderr):
                    if stream is not None:
                        stream.close()
        self.assertEqual(
            timeout_process.returncode, 0, timeout_stdout + timeout_stderr
        )
        self.assertIn("rejected", timeout_stdout)
        self.assertIn("UI INPUT TIMEOUT", timeout_stdout)

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            signal_process, _ = self.start_harness(
                """
                trap 'exit 143' TERM
                trap 'exit 130' INT
                observation_deadline=$((SECONDS + 30))
                printf 'waiting-for-observation\\n'
                read_observation_line answer 'Observed A: '
                printf 'accepted=%s\\n' "$answer"
                """,
                root,
                stdin=subprocess.PIPE,
            )
            try:
                ready = ""
                for _ in range(20):
                    next_line = signal_process.stdout.readline()
                    if next_line == "":
                        break
                    ready += next_line
                    if "waiting-for-observation" in ready:
                        break
                self.assertIn("waiting-for-observation", ready)
                signal_process.send_signal(signal.SIGTERM)
                signal_stdout, signal_stderr = signal_process.communicate(timeout=20)
                for stream in (signal_process.stdout, signal_process.stderr):
                    if stream is not None:
                        stream.close()
            finally:
                if signal_process.stdin is not None:
                    signal_process.stdin.close()
        self.assertEqual(
            signal_process.returncode, 143, signal_stdout + signal_stderr
        )
        self.assertNotIn("accepted=", signal_stdout)

    def test_marker_identity_requires_generation_and_pid(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            marker = root / "a.json"
            marker.write_text('{"generation": "g1", "pid": 123, "seq": 4}\n')
            result = self.run_harness(
                f"""
                printf 'match=%s\\n' "$(marker_identity_holds {marker} g1 123)"
                printf 'other-generation=%s\\n' "$(marker_identity_holds {marker} g2 123)"
                printf 'other-pid=%s\\n' "$(marker_identity_holds {marker} g1 456)"
                printf 'missing=%s\\n' "$(marker_identity_holds {marker}/absent g1 123)"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("match=yes", result.stdout)
        self.assertIn("other-generation=no", result.stdout)
        self.assertIn("other-pid=no", result.stdout)
        self.assertIn("missing=no", result.stdout)

    def test_launch_agents_inventory_distinguishes_zero_from_unknown(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            home = root / "home"
            result = self.run_harness(
                f"""
                mkdir -p {home}/Library/LaunchAgents
                launch_agents_matches org.muxhaven.test.hostlayout
                printf 'empty-exit=%s\\n' "$?"
                touch {home}/Library/LaunchAgents/org.muxhaven.test.hostlayout.host.plist
                launch_agents_matches org.muxhaven.test.hostlayout
                printf 'match-exit=%s\\n' "$?"
                touch {home}/Library/LaunchAgents/org.muxhaven.test.hostlayoutXother.plist
                launch_agents_matches org.muxhaven.test.hostlayout
                printf 'lookalike-exit=%s\\n' "$?"
                launch_agents_matches org.muxhaven.test.other
                printf 'other-exit=%s\\n' "$?"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("0\nempty-exit=0", result.stdout)
        self.assertIn("1\nmatch-exit=0", result.stdout)
        self.assertIn("1\nlookalike-exit=0", result.stdout)
        self.assertIn("0\nother-exit=0", result.stdout)

    def test_bounded_command_timeout_is_reported(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            self.fake(fakebin, "sleeper", "exec /bin/sleep 5\n")
            result = self.run_harness(
                f"""
                run_bounded 0.2 timeout-check {fakebin / "sleeper"}
                printf 'bounded-exit=%s\\n' "$?"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("bounded-exit=124", result.stdout)
        self.assertIn("bounded-timeout=timeout-check", result.stderr)

    def test_bounded_command_reaps_its_child_on_cancellation(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            sleeper_pid = root / "sleeper-pid"
            fakebin = root / "bin"
            build_fakebin(fakebin)
            self.fake(
                fakebin,
                "sleeper",
                f"printf '%s\\n' \"$$\" > {sleeper_pid}\nexec /bin/sleep 30\n",
            )
            process, _ = self.start_harness(
                f"""
                trap 'exit 143' TERM
                trap 'exit 130' INT
                run_bounded 30 cancel-check {fakebin / "sleeper"}
                printf 'bounded-exit=%s\\n' "$?"
                """,
                root,
            )
            for _ in range(200):
                if sleeper_pid.exists():
                    break
                time.sleep(0.05)
            self.assertTrue(sleeper_pid.exists(), "the bounded child never started")
            child = int(sleeper_pid.read_text().strip())
            process.send_signal(signal.SIGTERM)
            stdout, stderr = process.communicate(timeout=30)
            time.sleep(0.2)
            alive = True
            try:
                os.kill(child, 0)
            except ProcessLookupError:
                alive = False
        # Cancellation ends the caller through its own trap, after the owned child
        # group is reaped and the helper reports 128+signal.
        self.assertEqual(process.returncode, 143, stdout + stderr)
        self.assertIn("bounded-cancelled=cancel-check signal=15", stderr)
        self.assertNotIn("bounded-exit=", stdout)
        self.assertFalse(alive, "the owned child outlived operator cancellation")

    def test_driver_capture_reaps_its_child_on_cancellation(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            sleeper_pid = root / "sleeper-pid"
            fakebin = root / "bin"
            build_fakebin(fakebin)
            self.fake(
                fakebin,
                "sleeper",
                f"printf '%s\\n' \"$$\" > {sleeper_pid}\nexec /bin/sleep 30\n",
            )
            process, _ = self.start_harness(
                f"""
                root={root}
                trap 'exit 143' TERM
                trap 'exit 130' INT
                capture out control 30 cancel-capture {fakebin / "sleeper"}
                printf 'capture-exit=%s\\n' "$?"
                printf 'captured=%s\\n' "$out"
                """,
                root,
            )
            for _ in range(200):
                if sleeper_pid.exists():
                    break
                time.sleep(0.05)
            self.assertTrue(sleeper_pid.exists(), "the captured child never started")
            child = int(sleeper_pid.read_text().strip())
            process.send_signal(signal.SIGTERM)
            stdout, stderr = process.communicate(timeout=30)
            time.sleep(0.2)
            alive = True
            try:
                os.kill(child, 0)
            except ProcessLookupError:
                alive = False
        # The driver's cancellation trap must run while capture waits, so the
        # owned child group is reaped instead of running until its deadline.
        self.assertEqual(process.returncode, 143, stdout + stderr)
        self.assertIn("bounded-cancelled=cancel-capture signal=15", stderr)
        self.assertNotIn("capture-exit=", stdout)
        self.assertFalse(alive, "the captured child outlived operator cancellation")

    def test_ui_names_are_sealed_before_signing_and_bound_to_exact_paths(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            logs = root / "logs"
            logs.mkdir()
            binary = root / "fixture-binary"
            binary.write_text("binary\n")
            desktop = root / "desktop"
            preserved = root / "preserved"
            a_app = desktop / "Contents/Runtimes/MH-run-A.app"
            b_app = desktop / "Contents/Runtimes/MH-run-B.app"
            for app in (a_app, b_app):
                executable = app / "Contents/MacOS/hostlayout-fixture"
                executable.parent.mkdir(parents=True)
                executable.write_text("#!/bin/bash\nexit 0\n")
                executable.chmod(0o755)
            for app in (
                preserved / "MH-run-A.app",
                preserved / "MH-run-B.app",
            ):
                executable = app / "Contents/MacOS/hostlayout-fixture"
                executable.parent.mkdir(parents=True)
                executable.write_text("#!/bin/bash\nexit 0\n")
                executable.chmod(0o755)
            invocations = root / "codesign-invocations"
            self.fake(
                fakebin,
                "codesign",
                f"""
                for arg in "$@"; do last=$arg; done
                case "$*" in
                    *--sign*) cp "$last/Contents/Info.plist" "$FAKE_SIGNED_INFO"; printf '%s\\n' "$*" >> {invocations} ;;
                    *-dv*) printf 'CDHash=fixture-cdhash\\nAuthority=Developer ID Application: Fixture Test\\nTimestamp=Oct 30, 2026\\n' ;;
                esac
                exit 0
                """,
            )
            self.fake(fakebin, "plutil", "exit 0\n")
            a_bundle = "org.muxhaven.test.hostlayout.run.runtime.a"
            a_label = "org.muxhaven.test.hostlayout.run.host.a"
            a_plist = f"{a_label}.plist"
            b_bundle = "org.muxhaven.test.hostlayout.run.runtime.b"
            b_label = "org.muxhaven.test.hostlayout.run.host.b"
            b_plist = f"{b_label}.plist"
            result = self.run_harness(
                f"""
                root={root}
                desktop={desktop}
                preserved={preserved}
                logs={logs}
                binary={binary}
                identity=test-identity
                codesign_bin={fakebin / "codesign"}
                plutil_bin={fakebin / "plutil"}
                export FAKE_SIGNED_INFO={root}/signed-a.plist
                make_bundle {a_app} {a_bundle} {a_label} {a_plist} {root}/a.json 1 MH-run-A signed_a
                printf 'make-a-exit=%s\\n' "$?"
                export FAKE_SIGNED_INFO={root}/signed-b.plist
                make_bundle {b_app} {b_bundle} {b_label} {b_plist} {root}/b.json 1 MH-run-B signed_b
                printf 'make-b-exit=%s\\n' "$?"
                a_basename=MH-run-A.app
                b_basename=MH-run-B.app
                a_bundle={a_bundle}
                a_label={a_label}
                a_plist={a_plist}
                b_bundle={b_bundle}
                b_label={b_label}
                b_plist={b_plist}
                record_url_known a {preserved}/MH-run-A.app/Contents/Library/LaunchAgents/{a_plist}
                printf 'preserved-url-exit=%s\\n' "$?"
                record_url_known a {preserved}/A.app/Contents/Library/LaunchAgents/{a_plist}
                printf 'default-url-exit=%s\\n' "$?"
                record_url_known b {preserved}/MH-run-B.app/Contents/Library/LaunchAgents/{b_plist}
                printf 'preserved-b-url-exit=%s\\n' "$?"
                printf 'resolved-a=%s\\n' "$(executable_for a)"
                printf 'signature-cdhash=%s\\n' "$(printf '%s\\n' "$signed_a" | sed -n 's/^CDHash=//p')"
                """,
                root,
            )
            signed_a = plistlib.loads((root / "signed-a.plist").read_bytes())
            signed_b = plistlib.loads((root / "signed-b.plist").read_bytes())
            app_a = plistlib.loads((a_app / "Contents/Info.plist").read_bytes())
            app_b = plistlib.loads((b_app / "Contents/Info.plist").read_bytes())
            calls = [line.split() for line in invocations.read_text().splitlines()]
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("make-a-exit=0", result.stdout)
        self.assertIn("make-b-exit=0", result.stdout)
        self.assertIn("signature-cdhash=fixture-cdhash", result.stdout)
        # The names are already in Info.plist when codesign receives the bundle.
        for plist, name in (
            (signed_a, "MH-run-A"),
            (signed_b, "MH-run-B"),
            (app_a, "MH-run-A"),
            (app_b, "MH-run-B"),
        ):
            self.assertEqual(plist["CFBundleName"], name)
            self.assertEqual(plist["CFBundleDisplayName"], name)
        signs = [call for call in calls if "--sign" in call]
        self.assertEqual(len(signs), 2)
        self.assertEqual(signs[0][-1], str(a_app))
        self.assertEqual(signs[1][-1], str(b_app))
        # Only the explicit basename is a known controlled location.
        self.assertIn("preserved-url-exit=0", result.stdout)
        self.assertIn("preserved-b-url-exit=0", result.stdout)
        self.assertIn("default-url-exit=1", result.stdout)
        self.assertIn(f"resolved-a={preserved}/MH-run-A.app", result.stdout)

    def test_bundle_signing_signs_only_the_app_and_keeps_verification(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            logs = root / "logs"
            logs.mkdir()
            binary = root / "fixture-binary"
            binary.write_text("binary\n")
            invocations = root / "codesign-invocations"
            self.fake(
                fakebin,
                "codesign",
                f"""
                printf '%s\\n' "$*" >> {invocations}
                case "$*" in
                    *-dv*) printf 'Authority=Developer ID Application: Fixture Test\\nTimestamp=Oct 30, 2026\\n' ;;
                esac
                exit 0
                """,
            )
            self.fake(fakebin, "plutil", "exit 0\n")
            app = root / "A.app"
            bundle_id = "org.muxhaven.test.hostlayout.run.a"
            label = "org.muxhaven.test.hostlayout.run.host.a"
            result = self.run_harness(
                f"""
                root={root}
                logs={logs}
                binary={binary}
                identity=test-identity
                codesign_bin={fakebin / "codesign"}
                plutil_bin={fakebin / "plutil"}
                make_bundle {app} {bundle_id} {label} {label}.plist {root / "a.json"} 1
                printf 'bundle-exit=%s\\n' "$?"
                """,
                root,
            )
            calls = [line.split() for line in invocations.read_text().splitlines()]
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("bundle-exit=0", result.stdout)
        signs = [call for call in calls if "--sign" in call]
        # App signing already covers the bundle's sole main executable.
        self.assertEqual(len(signs), 1, f"expected one signing operation, got {signs}")
        sign = signs[0]
        self.assertEqual(sign[sign.index("--sign") + 1], "test-identity")
        self.assertEqual(sign[sign.index("--identifier") + 1], bundle_id)
        self.assertEqual(sign[-1], str(app))
        verify = [call for call in calls if "--verify" in call]
        self.assertEqual(len(verify), 1, f"expected one strict verification, got {verify}")
        self.assertIn("--deep", verify[0])
        self.assertIn("--strict", verify[0])
        self.assertEqual(verify[0][-1], str(app))
        inspect = [call for call in calls if "-dv" in call]
        self.assertEqual(len(inspect), 1, f"expected one signature inspection, got {inspect}")
        self.assertEqual(inspect[0][-1], str(app))

    def test_bundle_sign_failure_preserves_artifacts_without_registration(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            logs = root / "logs"
            logs.mkdir()
            binary = root / "fixture-binary"
            binary.write_text("binary\n")
            invocations = root / "codesign-invocations"
            self.fake(
                fakebin,
                "codesign",
                f"""
                printf '%s\\n' "$*" >> {invocations}
                case "$*" in
                    *--sign*) exit 42 ;;
                esac
                exit 0
                """,
            )
            self.fake(fakebin, "plutil", "exit 0\n")
            app = root / "A.app"
            label = "org.muxhaven.test.hostlayout.run.host.a"
            result = self.run_harness(
                f"""
                root={root}
                logs={logs}
                binary={binary}
                identity=test-identity
                codesign_bin={fakebin / "codesign"}
                plutil_bin={fakebin / "plutil"}
                ( make_bundle {app} org.muxhaven.test.hostlayout.run.a {label} {label}.plist {root / "a.json"} 1 )
                printf 'signing-exit=%s\\n' "$?"
                """,
                root,
            )
            calls = [line.split() for line in invocations.read_text().splitlines()]
            preserved_bundle = (app / "Contents/Info.plist").exists()
            attempted = root / "attempted-tools"
            attempted_tools = attempted.read_text() if attempted.exists() else ""
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("signing-exit=20", result.stdout)
        self.assertIn("SIGNING FAIL", result.stderr)
        self.assertIn(f"artifacts-preserved={root}", result.stderr)
        self.assertTrue(preserved_bundle)
        # The failed bundle sign is not retried, and verification never runs.
        self.assertEqual(len(calls), 1, f"expected one attempted signing call, got {calls}")
        self.assertIn("--sign", calls[0])
        self.assertEqual(calls[0][-1], str(app))
        self.assertEqual(attempted_tools, "", "a fail-fast sensitive fake was reached")

    def test_signing_failure_has_distinct_exit_code(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            logs = root / "logs"
            logs.mkdir()
            binary = root / "fixture-binary"
            binary.write_text("binary\n")
            self.fake(fakebin, "codesign", "exit 42\n")
            self.fake(fakebin, "plutil", "exit 0\n")
            result = self.run_harness(
                f"""
                root={root}
                logs={logs}
                binary={binary}
                identity=test-identity
                codesign_bin={fakebin / "codesign"}
                plutil_bin={fakebin / "plutil"}
                ( make_bundle {root / "A.app"} org.muxhaven.test.hostlayout.run.a org.muxhaven.test.hostlayout.run.host.a org.muxhaven.test.hostlayout.run.host.a.plist {root / "a.json"} 1 )
                printf 'signing-exit=%s\\n' "$?"
                """,
                root,
            )
            preserved_bundle = (root / "A.app/Contents/Info.plist").exists()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("signing-exit=20", result.stdout)
        self.assertIn("SIGNING FAIL", result.stderr)
        self.assertIn(f"artifacts-preserved={root}", result.stderr)
        self.assertTrue(preserved_bundle)

    def test_fixture_process_matching_uses_exact_run_argv(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            pids = {
                # Owned: this run's A service argv exactly as the harness declares it.
                4201: f"{root}/preserved/A.app/Contents/MacOS/hostlayout-fixture serve "
                      f"--plist-name org.muxhaven.test.hostlayout.run.host.a.plist --marker {root}/state/a.json",
                # Owned by another run: different root and namespace.
                4202: "/tmp/other/state/../../elsewhere/A.app/Contents/MacOS/hostlayout-fixture serve "
                      "--plist-name org.muxhaven.test.hostlayout.other.host.a.plist --marker /tmp/other/state/a.json",
                # Not a fixture service: editor merely mentions the basename.
                4203: "/usr/bin/vim /tmp/hostlayout-fixture",
                # A fixture binary outside serve mode.
                4204: f"{root}/A.app/Contents/MacOS/hostlayout-fixture status --plist-name org.muxhaven.test.hostlayout.run.host.a.plist",
                # Serves a fixture agent from a foreign root: not this run, but still
                # a recognised pre-existing fixture service for the preflight check.
                4205: f"{root}-not/A.app/Contents/MacOS/hostlayout-fixture serve --plist-name org.muxhaven.test.hostlayout.run.host.a.plist",
            }
            listing = root / "pgrep"
            listing.write_text("\n".join(str(pid) for pid in pids) + "\n")
            ps = root / "ps"
            ps.write_text(
                "#!/bin/bash\n"
                "shift 3\n"
                f'case "$1" in\n'
                + "".join(f'  {pid}) printf "%s\\n" {argv!r} ;;\n' for pid, argv in pids.items())
                + "  *) exit 1 ;;\n"
                "esac\n"
            )
            ps.chmod(0o755)
            self.fake(fakebin, "pgrep-listed", f"cat {listing}\n")
            result = self.run_harness(
                f"""
                root={root}
                a_plist=org.muxhaven.test.hostlayout.run.host.a.plist
                b_plist=org.muxhaven.test.hostlayout.run.host.b.plist
                pgrep_bin={fakebin / "pgrep-listed"}
                ps_bin={ps}
                printf 'this-run=%s\\n' "$(fixture_processes hostlayout-fixture this-run | tr '\\n' ,)"
                printf 'all=%s\\n' "$(fixture_processes hostlayout-fixture all | tr '\\n' ,)"
                printf 'state=%s\\n' "$(process_state hostlayout-fixture this-run)"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        # Only the exact this-run service argv is owned; the look-alikes and the
        # status invocation are not adopted.
        self.assertIn("this-run=4201,", result.stdout)
        self.assertIn("all=4201,4202,4205,", result.stdout)
        self.assertIn("state=present", result.stdout)

    def test_production_layout_process_ownership_requires_exact_namespace_only_argv(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            fakebin = root / "bin"
            build_fakebin(fakebin)
            namespace = "org.muxhaven.test.hostlayout.0123456789ab"
            key = "0" * 52 + "0123456789ab"
            app = root / "Runtimes" / key / "MuxHavenHostRuntime.app"
            executable = app / "Contents/MacOS/muxhaven-host"
            foreign_executable = (
                root / "personal/MuxHavenHostRuntime.app/Contents/MacOS/muxhaven-host"
            )
            commands = [
                f"{executable} --namespace {namespace}",
                f"{executable} --namespace org.muxhaven.test.hostlayout.ffffffffffff",
                f"{foreign_executable} --namespace {namespace}",
                f"{executable} serve --namespace {namespace}",
                f"{executable} --namespace {namespace} --plist-name {namespace}.host.{key}.plist",
                f"{executable.parent}/muxhaven-host-helper --namespace {namespace}",
            ]
            commands_file = root / "commands"
            commands_file.write_text("\n".join(commands) + "\n")
            ps = root / "ps"
            ps.write_text(
                "#!/bin/bash\n"
                "shift 3\n"
                'case "$1" in\n'
                f"  5201) printf '%s\\n' {commands[0]!r} ;;\n"
                f"  5202) printf '%s\\n' {commands[1]!r} ;;\n"
                "  *) exit 1 ;;\n"
                "esac\n"
            )
            ps.chmod(0o755)
            ps_fail = root / "ps-fail"
            ps_fail.write_text("#!/bin/bash\nexit 1\n")
            ps_fail.chmod(0o755)
            for pid in (5201, 5202):
                self.fake(fakebin, f"pgrep-{pid}", f"printf '{pid}\\n'\n")
            result = self.run_harness(
                f"""
                layout=production-layout
                root={root}
                namespace={namespace}
                production_published={app}
                a_bundle={namespace}.hostruntime.{key}
                a_label={namespace}.host.{key}
                a_plist={namespace}.host.{key}.plist
                fixture_name=muxhaven-host
                index=0
                while IFS= read -r command; do
                    index=$((index + 1))
                    if fixture_argv_owned side:a "$command"; then result=owned; else result=foreign; fi
                    printf 'argv-%s=%s\\n' "$index" "$result"
                done < {commands_file}
                pgrep_bin={fakebin}/pgrep-5201
                ps_bin={ps}
                printf 'owned-state=%s\\n' "$(process_state muxhaven-host side:a)"
                pgrep_bin={fakebin}/pgrep-5202
                printf 'foreign-state=%s\\n' "$(process_state muxhaven-host side:a)"
                pgrep_bin={fakebin}/pgrep-5201
                ps_bin={ps_fail}
                process_state muxhaven-host side:a
                printf 'unknown-exit=%s\\n' "$?"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("argv-1=owned", result.stdout)
        for index in range(2, 7):
            self.assertIn(f"argv-{index}=foreign", result.stdout)
        self.assertIn("owned-state=present", result.stdout)
        self.assertIn("foreign-state=absent", result.stdout)
        self.assertIn("unknown\nunknown-exit=1", result.stdout)

    def test_process_inventory_reports_unknown_when_inspection_fails(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            listing = root / "pgrep"
            listing.write_text("4201\n")
            ps_log = root / "ps-invocations"
            ps = root / "ps"
            ps.write_text(
                "#!/bin/bash\n"
                f'printf "%s\\n" "$*" >> {ps_log}\n'
                "exit 1\n"
            )
            ps.chmod(0o755)
            self.fake(fakebin, "pgrep-listed", f"cat {listing}\n")
            result = self.run_harness(
                f"""
                root={root}
                pgrep_bin={fakebin / "pgrep-listed"}
                ps_bin={ps}
                fixture_processes hostlayout-fixture this-run
                printf 'inventory-exit=%s\\n' "$?"
                process_state hostlayout-fixture this-run
                printf 'state-exit=%s\\n' "$?"
                """,
                root,
            )
            ps_invocations = ps_log.read_text() if ps_log.exists() else ""
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        # A successful candidate enumeration followed by a failed inspection is an
        # unknown inventory, not an empty one; the candidate is never adopted.
        self.assertIn("inventory-exit=1", result.stdout)
        self.assertIn("unknown\nstate-exit=1", result.stdout)
        self.assertIn("-o command= -p 4201", ps_invocations)
        self.assertNotIn("present", result.stdout)

    def test_fixture_process_matching_reports_absence_and_unknown(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            self.fake(fakebin, "pgrep-none", "exit 1\n")
            self.fake(fakebin, "pgrep-broken", "exit 3\n")
            result = self.run_harness(
                f"""
                root={root}
                pgrep_bin={fakebin / "pgrep-none"}
                printf 'absent=%s\\n' "$(process_state hostlayout-fixture this-run)"
                printf 'absent-exit=%s\\n' "$?"
                pgrep_bin={fakebin / "pgrep-broken"}
                process_state hostlayout-fixture this-run
                printf 'unknown-exit=%s\\n' "$?"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("absent=absent\nabsent-exit=0", result.stdout)
        self.assertIn("unknown\nunknown-exit=1", result.stdout)

    def test_service_logs_are_created_restricted(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            logs = root / "logs"
            logs.mkdir()
            binary = root / "fixture-binary"
            binary.write_text("binary\n")
            self.fake(
                fakebin,
                "codesign",
                """
                case "$*" in
                    *-dv*) printf 'Authority=Developer ID Application: Fixture Test\\nTimestamp=Oct 30, 2026\\n' ;;
                esac
                exit 0
                """,
            )
            self.fake(fakebin, "plutil", "exit 0\n")
            label = "org.muxhaven.test.hostlayout.run.host.a"
            result = self.run_harness(
                f"""
                root={root}
                logs={logs}
                binary={binary}
                identity=test-identity
                codesign_bin={fakebin / "codesign"}
                plutil_bin={fakebin / "plutil"}
                umask 000
                make_bundle {root / "A.app"} org.muxhaven.test.hostlayout.run.a {label} {label}.plist {root / "a.json"} 1
                printf 'bundle-exit=%s\\n' "$?"
                printf 'out-mode=%s\\n' "$(stat -f %Lp {logs}/{label}.out)"
                printf 'err-mode=%s\\n' "$(stat -f %Lp {logs}/{label}.err)"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("bundle-exit=0", result.stdout)
        self.assertIn("out-mode=600", result.stdout)
        self.assertIn("err-mode=600", result.stdout)

    def test_relocation_resolves_preserved_executable(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            preserved = root / "preserved"
            executable = preserved / "A.app/Contents/MacOS/hostlayout-fixture"
            executable.parent.mkdir(parents=True)
            executable.write_text("#!/bin/bash\nexit 0\n")
            executable.chmod(0o755)
            result = self.run_harness(
                f"""
                preserved={preserved}
                a_exe={root}/desktop/Contents/Runtimes/A.app/Contents/MacOS/hostlayout-fixture
                b_exe={root}/desktop/Contents/Runtimes/B.app/Contents/MacOS/hostlayout-fixture
                printf 'resolved=%s\\n' "$(executable_for a)"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"resolved={executable}", result.stdout)

    def test_stale_pid_bookkeeping_cannot_signal_an_unrelated_process(self) -> None:
        # The fake fixture previously trusted a numeric pid plus synthetic command
        # text. A recycled pid could therefore select an unrelated process. Keep a
        # harmless foreign process alive, plant exactly that bookkeeping, and verify
        # the unregister path leaves it running.
        foreign = subprocess.Popen(["/bin/sleep", "30"])
        try:
            with tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                app = root / "package/A.app"
                macos = app / "Contents/MacOS"
                macos.mkdir(parents=True)
                (app / "Contents/Info.plist").write_text(
                    textwrap.dedent(
                        """\
                        <?xml version="1.0" encoding="UTF-8"?>
                        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                        <plist version="1.0"><dict>
                        <key>CFBundleIdentifier</key><string>org.muxhaven.test.hostlayout.legacy</string>
                        </dict></plist>
                        """
                    )
                )
                fixture = macos / "fixture-driver.sh"
                fixture.write_text(FIXTURE_DRIVER)
                fixture.chmod(0o755)
                (root / "pids").mkdir()
                (root / "cmd").mkdir()
                (root / "pids/a.pid").write_text(f"{foreign.pid}\n")
                (root / "cmd" / str(foreign.pid)).write_text(
                    f"{app}/Contents/MacOS/hostlayout-fixture serve "
                    f"--plist-name stale.plist --marker {root}/state/a.json\n"
                )
                result = subprocess.run(
                    ["/bin/bash", str(fixture), "unregister"],
                    capture_output=True,
                    text=True,
                    timeout=20,
                    env={
                        "PATH": SYSTEM_PATH,
                        "FAKE_ROOT": str(root),
                        "FAKE_LAYOUT": "legacy",
                        "FAKE_FIXTURE_LOG": str(root / "fixture.log"),
                    },
                )
                time.sleep(0.2)
                alive = foreign.poll() is None
        finally:
            if foreign.poll() is None:
                foreign.terminate()
            foreign.wait(timeout=5)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("result=already-unregistered", result.stdout)
        self.assertTrue(alive, "stale pid bookkeeping signalled an unrelated process")

    def test_driver_teardown_does_not_signal_stale_pid_bookkeeping(self) -> None:
        # The driver's finalizer used to scan saved pid files. Run a failing driver
        # (so its disposable root survives) with a foreign pid and synthetic command
        # planted in that root; the unrelated process must remain alive.
        foreign = subprocess.Popen(["/bin/sleep", "30"])
        try:
            with tempfile.TemporaryDirectory() as temporary:
                result = self.run_driver(
                    "versioned",
                    Path(temporary).resolve(),
                    {"FAKE_REUSE_FAIL": "1", "FAKE_STALE_PID": str(foreign.pid)},
                )
                time.sleep(0.2)
                alive = foreign.poll() is None
        finally:
            if foreign.poll() is None:
                foreign.terminate()
            foreign.wait(timeout=5)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(alive, "driver teardown signalled an unrelated process")

    def test_driver_finalizer_waits_for_a_revoked_writer(self) -> None:
        # The revoking unregister waits only briefly. A deliberately slow writer
        # must still be tracked by its ownership token after the lease is gone, or
        # the finalizer can return while the writer is alive. Its pid bookkeeping is
        # removed only at self-exit; the test observes that, it does not signal it.
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            result = self.run_driver(
                "versioned",
                root,
                {"FAKE_REUSE_FAIL": "1", "FAKE_WRITER_EXIT_DELAY": "2"},
            )
            run_root = root / "run"
            owner_file = run_root / "writers" / "a.owned"
            pid_file = run_root / "pids" / "a.pid"
            writer_was_still_booked = owner_file.exists()
            # Let the test-owned slow writer finish without sending any signal, so
            # the temporary root is not removed underneath it.
            for _ in range(100):
                if not owner_file.exists():
                    break
                time.sleep(0.05)
            preserved = run_root.exists()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(preserved)
        self.assertFalse(
            writer_was_still_booked,
            "the finalizer returned while a revoked writer was still alive",
        )
        self.assertFalse(pid_file.exists(), "the writer left pid bookkeeping behind")

    def test_finalizer_reports_an_owned_writer_timeout(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            run_root = Path(temporary)
            writers = run_root / "writers"
            writers.mkdir()
            (writers / "a.owned").write_text("")
            started = time.monotonic()
            with self.assertRaisesRegex(
                AssertionError, r"marker writer\(s\) did not stop within 0.1s"
            ) as raised:
                wait_for_owned_writers(run_root, timeout=0.1)
            elapsed = time.monotonic() - started
        self.assertIn("a", str(raised.exception))
        self.assertGreaterEqual(elapsed, 0.1)

    def test_versioned_driver_shares_one_inventory_per_phase(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            result = self.run_driver("versioned", Path(temporary).resolve())
            calls = self.sfltool_invocations(result)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("GATE PASS: versioned layout, 0 failed assertions", result.stdout)
        self.assertIn("cleanup=root-removed", result.stdout)
        namespace = next(
            field.split("=", 1)[1]
            for line in result.stdout.splitlines()
            for field in line.split()
            if field.startswith("namespace=")
        )
        # preflight, post-registration, post-B-unregister, post-reuse, final cleanup.
        self.assertEqual(len(calls), 5, "\n".join(calls))
        labels = dict(line.split(":", 1) for line in calls)
        self.assertEqual(labels["1"], "")
        # One registration observation is reused for both counts and A's Login
        # Items record; it sees the two owners registered together.
        self.assertEqual(labels["2"], f"{namespace}.host.a,{namespace}.host.b")
        self.assertEqual(labels["3"], f"{namespace}.host.a")
        self.assertEqual(labels["4"], f"{namespace}.host.a")
        # The final snapshot is one observation after both owners unregistered.
        self.assertEqual(labels["5"], "")

    def test_production_layout_driver_reuses_key_without_registration_mutation(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            result = self.run_driver("production-layout", Path(temporary).resolve())
            counters = result.counters  # type: ignore[attr-defined]
            fixture_log = counters / "fixture-invocations"
            invocations = (
                fixture_log.read_text().splitlines() if fixture_log.exists() else []
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(
            "PRODUCTION LAYOUT PASS: same-key reuse, zero registration mutations",
            result.stdout,
        )
        self.assertIn("cleanup=root-removed", result.stdout)
        modes = [line.split()[1] for line in invocations]
        self.assertEqual(modes.count("register"), 1, "\n".join(invocations))
        self.assertEqual(modes.count("unregister"), 1, "\n".join(invocations))
        self.assertEqual(modes[0], "register", "\n".join(invocations))
        self.assertIn("status", modes, "\n".join(invocations))

    def test_inspect_driver_reports_unique_names_and_retains_private_evidence(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()

            def answers(output: str) -> list[str]:
                run_id = next(
                    line.split("=", 1)[1].split()[0]
                    for line in output.splitlines()
                    if line.startswith("run-id=")
                )
                return [
                    f"MH-{run_id}-A",
                    f"MH-{run_id}-B",
                    "both-rows-unambiguous",
                ]

            result = self.run_inspect_driver(root, answer_factory=answers)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            run_id = next(
                line.split("=", 1)[1].split()[0]
                for line in result.stdout.splitlines()
                if line.startswith("run-id=")
            )
            namespace = f"org.muxhaven.test.hostlayout.{run_id}"
            a_name = f"MH-{run_id}-A"
            b_name = f"MH-{run_id}-B"
            run_root = root / "run"
            evidence = run_root / "evidence"
            a_app = run_root / "desktop/Contents/Runtimes" / f"{a_name}.app"
            b_app = run_root / "desktop/Contents/Runtimes" / f"{b_name}.app"
            self.assertTrue(run_root.exists(), "inspection evidence must remain available")
            self.assertTrue(a_app.is_dir())
            self.assertTrue(b_app.is_dir())
            self.assertFalse((run_root / "desktop/Contents/Runtimes/A.app").exists())
            self.assertFalse((run_root / "desktop/Contents/Runtimes/B.app").exists())
            self.assertEqual(
                plistlib.loads((a_app / "Contents/Info.plist").read_bytes())[
                    "CFBundleName"
                ],
                a_name,
            )
            self.assertEqual(
                plistlib.loads((b_app / "Contents/Info.plist").read_bytes())[
                    "CFBundleDisplayName"
                ],
                b_name,
            )
            self.assertIn(f"ui-name-a={a_name}", result.stdout)
            self.assertIn(f"ui-name-b={b_name}", result.stdout)
            self.assertIn("ui-counts-order-toggle=not-identity-evidence", result.stdout)
            self.assertIn(
                "INSPECTION PASS: both login-item identities were human-attested",
                result.stdout,
            )
            self.assertIn("cleanup=services-unregistered history=absent", result.stdout)
            self.assertIn(f"artifacts-preserved={run_root}", result.stdout)
            self.assertNotIn("GATE PASS: versioned layout", result.stdout)
            self.assertNotIn("the desktop wrapper is gone", result.stdout)
            self.assertNotIn("reuse leaves", result.stdout)
            window = int(
                next(
                    line.split("=", 1)[1].rstrip("s")
                    for line in result.stdout.splitlines()
                    if line.startswith("ui-observation-window=")
                )
            )
            self.assertGreaterEqual(window, 1)
            self.assertLessEqual(window, 60)

            receipt_path = evidence / "identity-receipt.txt"
            receipt = receipt_path.read_text()
            self.assertEqual(receipt_path.stat().st_mode & 0o777, 0o600)
            fields = dict(
                line.split("=", 1) for line in receipt.splitlines() if "=" in line
            )
            self.assertEqual(fields["run-id"], run_id)
            self.assertEqual(fields["namespace"], namespace)
            self.assertEqual(fields["mode"], "inspect-login-items")
            self.assertEqual(fields["a-name"], a_name)
            self.assertEqual(fields["b-name"], b_name)
            self.assertEqual(fields["a-bundle-basename"], f"{a_name}.app")
            self.assertEqual(fields["b-bundle-basename"], f"{b_name}.app")
            self.assertEqual(fields["a-app-path"], str(a_app.resolve()))
            self.assertEqual(fields["b-app-path"], str(b_app.resolve()))
            self.assertEqual(fields["a-bundle-id"], f"{namespace}.runtime.a")
            self.assertEqual(fields["b-bundle-id"], f"{namespace}.runtime.b")
            self.assertEqual(fields["a-label"], f"{namespace}.host.a")
            self.assertEqual(fields["b-label"], f"{namespace}.host.b")
            self.assertEqual(fields["a-host-id"], "host-a")
            self.assertEqual(fields["b-host-id"], "host-b")
            self.assertEqual(fields["a-signature-cdhash"], "fixture-cdhash")
            self.assertEqual(fields["b-signature-cdhash"], "fixture-cdhash")
            for stage in (
                "a-register.txt",
                "b-register.txt",
                "a-status.txt",
                "b-status.txt",
                "a-cleanup-status.txt",
                "b-cleanup-status.txt",
                "a-unregister.txt",
                "b-unregister.txt",
                "a-signature.txt",
                "b-signature.txt",
            ):
                path = evidence / stage
                self.assertTrue(path.is_file(), stage)
                self.assertEqual(path.stat().st_mode & 0o777, 0o600, stage)
            self.assertIn("exit=0", (evidence / "a-register.txt").read_text())
            self.assertIn("result=registered", (evidence / "a-register.txt").read_text())
            self.assertIn("result=observed", (evidence / "a-status.txt").read_text())
            self.assertIn("status-after=enabled", (evidence / "a-status.txt").read_text())
            self.assertIn(
                "marker-host-id-matches=true", (evidence / "a-status.txt").read_text()
            )
            self.assertIn("marker-alive=true", (evidence / "b-status.txt").read_text())
            # The handoff observation is enabled evidence; cleanup status is a
            # distinct fresh not-registered receipt for each owner.
            for side in ("a", "b"):
                handoff = (evidence / f"{side}-status.txt").read_text()
                cleanup = (evidence / f"{side}-cleanup-status.txt").read_text()
                self.assertIn("exit=0", cleanup)
                self.assertIn("result=observed", cleanup)
                self.assertIn("status-after=not-registered", cleanup)
                self.assertIn("status-after=enabled", handoff)
                self.assertNotEqual(handoff, cleanup)
            self.assertEqual(
                fields["a-cleanup-status-evidence"],
                str(evidence / "a-cleanup-status.txt"),
            )
            self.assertEqual(
                fields["b-cleanup-status-evidence"],
                str(evidence / "b-cleanup-status.txt"),
            )
            self.assertIn(
                "result=unregistered", (evidence / "a-unregister.txt").read_text()
            )
            self.assertIn(
                "status-after=not-registered",
                (evidence / "b-unregister.txt").read_text(),
            )
            self.assertIn(
                "CDHash=fixture-cdhash", (evidence / "a-signature.txt").read_text()
            )
            observation = (evidence / "observation.txt").read_text()
            self.assertIn(f"a-observed-name={a_name}", observation)
            self.assertIn(f"b-observed-name={b_name}", observation)
            self.assertIn("attestation=both-rows-unambiguous", observation)
            codesign_calls = (
                result.counters / "codesign-invocations"  # type: ignore[attr-defined]
            ).read_text().splitlines()
            fixture_calls = (
                result.counters / "fixture-invocations"  # type: ignore[attr-defined]
            ).read_text().splitlines()
            calls = self.sfltool_invocations(result)
            # Two bundle signs and three inventories: preflight, registration, cleanup.
            signs = [call for call in codesign_calls if "--sign" in call]
            self.assertEqual(len(signs), 2, "\n".join(codesign_calls))
            self.assertEqual(signs[0].split()[-1], str(a_app))
            self.assertEqual(signs[1].split()[-1], str(b_app))
            self.assertEqual(len(calls), 3, "\n".join(calls))
            self.assertEqual(
                len([line for line in fixture_calls if " unregister " in line]), 2
            )
            labels = dict(line.split(":", 1) for line in calls)
            self.assertEqual(labels["1"], "")
            self.assertEqual(labels["2"], f"{namespace}.host.a,{namespace}.host.b")
            self.assertEqual(labels["3"], "")

    def test_inspect_driver_accepts_the_declared_physical_basename_rows(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()

            def answers(output: str) -> list[str]:
                run_id = next(
                    line.split("=", 1)[1].split()[0]
                    for line in output.splitlines()
                    if line.startswith("run-id=")
                )
                return [
                    f"MH-{run_id}-A.app",
                    f"MH-{run_id}-B.app",
                    "both-rows-unambiguous",
                ]

            result = self.run_inspect_driver(root, answer_factory=answers)
            run_root = root / "run"
            observation = (run_root / "evidence/observation.txt").read_text()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        run_id = next(
            line.split("=", 1)[1].split()[0]
            for line in result.stdout.splitlines()
            if line.startswith("run-id=")
        )
        a_basename = f"MH-{run_id}-A.app"
        b_basename = f"MH-{run_id}-B.app"
        self.assertIn("INSPECTION PASS", result.stdout)
        self.assertIn(f"ui-expected-a-basename={a_basename}", result.stdout)
        self.assertIn(f"ui-expected-b-basename={b_basename}", result.stdout)
        self.assertIn(f"a-observed-name={a_basename}", observation)
        self.assertIn(f"b-observed-name={b_basename}", observation)
        self.assertIn("attestation=both-rows-unambiguous", observation)

    def test_inspect_driver_retains_disabled_history_and_evidence(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()

            def answers(output: str) -> list[str]:
                run_id = next(
                    line.split("=", 1)[1].split()[0]
                    for line in output.splitlines()
                    if line.startswith("run-id=")
                )
                return [
                    f"MH-{run_id}-A",
                    f"MH-{run_id}-B",
                    "both-rows-unambiguous",
                ]

            result = self.run_inspect_driver(
                root, answer_factory=answers, environment={"FAKE_HISTORY": "1"}
            )
            run_root = root / "run"
            calls = self.sfltool_invocations(result)
            evidence = run_root / "evidence"
            preserved = run_root.exists()
            receipt = (evidence / "identity-receipt.txt").exists()
            observation = (evidence / "observation.txt").exists()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("record=retained-history", result.stdout)
        self.assertIn("cleanup=services-unregistered history=retained-disabled", result.stdout)
        self.assertIn("INSPECTION PASS", result.stdout)
        self.assertNotIn("GATE PASS: versioned layout", result.stdout)
        self.assertTrue(preserved)
        self.assertTrue(receipt)
        self.assertTrue(observation)
        self.assertEqual(len(calls), 3, "\n".join(calls))

    def test_inspect_driver_rejects_a_truncated_observed_row_and_cleans_up(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()

            def answers(output: str) -> list[str]:
                run_id = next(
                    line.split("=", 1)[1].split()[0]
                    for line in output.splitlines()
                    if line.startswith("run-id=")
                )
                return [
                    f"MH-{run_id}",
                    f"MH-{run_id}-B",
                    "both-rows-unambiguous",
                ]

            result = self.run_inspect_driver(root, answer_factory=answers)
            run_root = root / "run"
            fixture_calls = (
                result.counters / "fixture-invocations"  # type: ignore[attr-defined]
            ).read_text().splitlines()
            calls = self.sfltool_invocations(result)
            unregister_evidence = (run_root / "evidence/a-unregister.txt").exists()
            preserved = run_root.exists()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("UI OBSERVATION REJECTED", result.stderr)
        self.assertIn("A row", result.stderr)
        self.assertNotIn("INSPECTION PASS", result.stdout)
        self.assertTrue(unregister_evidence)
        self.assertTrue(preserved)
        self.assertEqual(len(calls), 3, "\n".join(calls))
        self.assertEqual(len([line for line in fixture_calls if " unregister " in line]), 2)

    def test_inspect_driver_rejects_an_extra_suffix_observed_row_and_cleans_up(self) -> None:
        # A's exact declared physical basename is accepted, but B's extra suffix is
        # not an exact declaration and must fail rather than be normalized.
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()

            def answers(output: str) -> list[str]:
                run_id = next(
                    line.split("=", 1)[1].split()[0]
                    for line in output.splitlines()
                    if line.startswith("run-id=")
                )
                return [
                    f"MH-{run_id}-A.app",
                    f"MH-{run_id}-B.app.backup",
                    "both-rows-unambiguous",
                ]

            result = self.run_inspect_driver(root, answer_factory=answers)
            run_root = root / "run"
            fixture_calls = (
                result.counters / "fixture-invocations"  # type: ignore[attr-defined]
            ).read_text().splitlines()
            calls = self.sfltool_invocations(result)
            observation = (run_root / "evidence/observation.txt").exists()
            preserved = run_root.exists()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("UI OBSERVATION REJECTED", result.stderr)
        self.assertIn("B row", result.stderr)
        self.assertNotIn("INSPECTION PASS", result.stdout)
        self.assertFalse(observation)
        self.assertTrue(preserved)
        self.assertEqual(len(calls), 3, "\n".join(calls))
        self.assertEqual(len([line for line in fixture_calls if " unregister " in line]), 2)

    def test_inspect_driver_rejects_an_ambiguous_attestation_and_cleans_up(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()

            def answers(output: str) -> list[str]:
                run_id = next(
                    line.split("=", 1)[1].split()[0]
                    for line in output.splitlines()
                    if line.startswith("run-id=")
                )
                return [
                    f"MH-{run_id}-A",
                    f"MH-{run_id}-B",
                    "counts-are-enough",
                ]

            result = self.run_inspect_driver(root, answer_factory=answers)
            run_root = root / "run"
            fixture_calls = (
                result.counters / "fixture-invocations"  # type: ignore[attr-defined]
            ).read_text().splitlines()
            calls = self.sfltool_invocations(result)
            observation = (run_root / "evidence/observation.txt").exists()
            preserved = run_root.exists()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("UI OBSERVATION REJECTED", result.stderr)
        self.assertIn("attestation", result.stderr)
        self.assertNotIn("INSPECTION PASS", result.stdout)
        self.assertFalse(observation)
        self.assertTrue(preserved)
        self.assertEqual(len(calls), 3, "\n".join(calls))
        self.assertEqual(len([line for line in fixture_calls if " unregister " in line]), 2)

    def test_inspect_driver_treats_eof_as_a_scoped_failure(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            result = self.run_inspect_driver(root, eof_after_run_id=True)
            run_root = root / "run"
            fixture_calls = (
                result.counters / "fixture-invocations"  # type: ignore[attr-defined]
            ).read_text().splitlines()
            calls = self.sfltool_invocations(result)
            preserved = run_root.exists()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(
            "UI INPUT END" in result.stdout or "UI INPUT TIMEOUT" in result.stdout,
            result.stdout + result.stderr,
        )
        self.assertNotIn("INSPECTION PASS", result.stdout)
        self.assertTrue(preserved)
        self.assertEqual(len(calls), 3, "\n".join(calls))
        self.assertEqual(len([line for line in fixture_calls if " unregister " in line]), 2)

    def test_inspect_driver_treats_a_signal_as_a_scoped_failure(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            result = self.run_inspect_driver(
                root, signal_after="Observed full name for MH-"
            )
            run_root = root / "run"
            fixture_calls = (
                result.counters / "fixture-invocations"  # type: ignore[attr-defined]
            ).read_text().splitlines()
            calls = self.sfltool_invocations(result)
            preserved = run_root.exists()
        self.assertEqual(result.returncode, 143, result.stdout + result.stderr)
        self.assertNotIn("INSPECTION PASS", result.stdout)
        self.assertTrue(preserved)
        self.assertEqual(len(calls), 3, "\n".join(calls))
        self.assertEqual(len([line for line in fixture_calls if " unregister " in line]), 2)

    def test_inspect_driver_cleans_up_a_partial_registration(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            result = self.run_inspect_driver(
                root, environment={"FAKE_REGISTER_FAIL": "1"}
            )
            run_root = root / "run"
            calls = self.sfltool_invocations(result)
            a_evidence = (run_root / "evidence/a-unregister.txt").exists()
            b_evidence = (run_root / "evidence/b-unregister.txt").exists()
            preserved = run_root.exists()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("A registration invocation failed", result.stderr)
        self.assertTrue(a_evidence, "the attempted owner's unregister evidence is missing")
        self.assertFalse(b_evidence, "B was never attempted")
        self.assertTrue(preserved)
        self.assertEqual(len(calls), 2, "\n".join(calls))

    def test_legacy_driver_shares_the_singleton_inventory(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            result = self.run_driver("legacy", Path(temporary))
            calls = self.sfltool_invocations(result)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("LEGACY CONTROL: singleton layout failed only the expected isolation assertions", result.stdout)
        # preflight, the shared A/B registration, and one final cleanup observation.
        self.assertEqual(len(calls), 3, "\n".join(calls))
        labels = dict(line.split(":", 1) for line in calls)
        self.assertEqual(labels["1"], "")
        self.assertEqual(len(labels["2"].split(",")), 1)
        self.assertEqual(labels["3"], "")

    def test_lingering_record_does_not_pass_cleanup(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            result = self.run_driver("versioned", Path(temporary), {"FAKE_LINGER_A": "1"})
            preserved = (Path(temporary) / "run").exists()
            calls = self.sfltool_invocations(result)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("CLEANUP BLOCKED", result.stdout)
        self.assertIn("CLEANUP INCOMPLETE", result.stdout)
        self.assertTrue(preserved, "a failed cleanup must preserve artifacts")
        # One observation per phase. The final snapshot already proves the
        # lingering record; the EXIT cleanup reuses it (both unregister attempts
        # report already-unregistered) instead of polling the sensitive inventory.
        self.assertEqual(len(calls), 5)

    def test_refused_inventory_is_not_retried_by_the_exit_cleanup(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            result = self.run_driver("versioned", Path(temporary), {"FAKE_SFLTOOL_FAIL_ON": "3"})
            calls = self.sfltool_invocations(result)
            preserved = (Path(temporary) / "run").exists()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        # The third observation (after B unregisters) is refused; cleanup must not
        # try the sensitive inventory again, and refusal is unknown, not absence.
        self.assertEqual(len(calls), 3)
        self.assertIn("CLEANUP UNKNOWN", result.stdout)
        self.assertIn("CLEANUP INCOMPLETE", result.stdout)
        self.assertTrue(preserved)
        self.assertNotIn("GATE PASS", result.stdout)

    def test_error_cleanup_takes_one_observation_when_none_followed_cleanup(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            result = self.run_driver(
                "versioned", Path(temporary), {"FAKE_REUSE_FAIL": "1"}
            )
            calls = self.sfltool_invocations(result)
            preserved = (Path(temporary) / "run").exists()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("the A reuse invocation failed", result.stderr)
        self.assertTrue(preserved)
        # preflight, registration, after-B-unregister, then exactly one new
        # observation after the EXIT cleanup unregistered both owners. The
        # post-B snapshot predates those unregisters and is never reused.
        self.assertEqual(len(calls), 4, "\n".join(calls))
        labels = dict(line.split(":", 1) for line in calls)
        self.assertEqual(labels["3"].count(","), 0)
        self.assertEqual(labels["4"], "")

    def test_refusal_after_a_failed_registration_is_unknown_and_not_retried(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            result = self.run_driver(
                "versioned",
                Path(temporary),
                {"FAKE_REGISTER_FAIL": "1", "FAKE_SFLTOOL_FAIL_ON": "2"},
            )
            calls = self.sfltool_invocations(result)
            preserved = (Path(temporary) / "run").exists()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("the A registration invocation failed", result.stderr)
        self.assertTrue(preserved)
        # The registration attempt is still unregistered by the EXIT trap, but the
        # sensitive inventory refused once during cleanup and must not be retried:
        # one preflight plus one refused cleanup observation, reported as unknown.
        self.assertEqual(len(calls), 2, "\n".join(calls))
        self.assertIn("CLEANUP UNKNOWN", result.stdout)
        self.assertNotIn("CLEANUP FAIL: service record remains", result.stdout)

    def test_malformed_inventory_fails_closed_without_a_retry(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            result = self.run_driver("versioned", Path(temporary), {"FAKE_SFLTOOL_NOISE_ON": "2"})
            calls = self.sfltool_invocations(result)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        # An unrecognised successful observation after registration is unknown: the
        # run stops there and never re-observes the sensitive inventory.
        self.assertEqual(len(calls), 2)
        self.assertIn("the service record inventory is unknown (after registration)", result.stderr)
        self.assertNotIn("ASSERT PASS: A and B are separately registered", result.stdout)
        self.assertNotIn("GATE PASS", result.stdout)

    def test_namespace_collision_is_scoped_to_one_generated_namespace(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            namespace = "org.muxhaven.test.hostlayout.run"
            foreign = "org.muxhaven.test.hostlayout.other"
            empty = root / "snapshot-empty"
            empty.write_text(
                native_dump([(os.geteuid(), [native_item(1, "8.org.example.unrelated")])])
            )
            current = root / "snapshot-current"
            current.write_text(
                native_dump(
                    [
                        (
                            os.geteuid(),
                            [
                                native_item(
                                    1,
                                    f"8.{namespace}.host.a",
                                    parent=f"2.{namespace}.runtime.a",
                                )
                            ],
                        )
                    ]
                )
            )

            def services(name: str, label: str | None) -> Path:
                path = root / name
                body = [
                    f"gui/{os.geteuid()} = {{",
                    "\tservices = {",
                    "\t\t100\t-\tcom.apple.sentinel",
                ]
                if label is not None:
                    body.append(f"\t\t200\t-\t{label}")
                body.extend(["\t}", "}"])
                path.write_text("\n".join(body) + "\n")
                return path

            self.fake(fakebin, "launchctl-empty", f"cat {services('services-empty', None)}\n")
            self.fake(
                fakebin,
                "launchctl-foreign",
                f"cat {services('services-foreign', f'{foreign}.host.a')}\n",
            )
            self.fake(
                fakebin,
                "launchctl-current",
                f"cat {services('services-current', f'{namespace}.host.a')}\n",
            )
            self.fake(fakebin, "launchctl-broken", "exit 9\n")
            result = self.run_harness(
                f"""
                namespace={namespace}
                foreign={foreign}
                snapshot_empty=$(cat {empty})
                snapshot_current=$(cat {current})
                mkdir -p "$HOME/Library/LaunchAgents"
                check() {{
                    name=$1 launch=$2 snapshot=$3
                    launchctl_bin=$launch
                    if kind=$(namespace_collision "$namespace" "$snapshot"); then
                        status=0
                    else
                        status=$?
                    fi
                    printf '%s-exit=%s kind=%s\\n' "$name" "$status" "$kind"
                }}
                check unrelated-service {fakebin / "launchctl-foreign"} "$snapshot_empty"
                check current-service {fakebin / "launchctl-current"} "$snapshot_empty"
                check current-record {fakebin / "launchctl-empty"} "$snapshot_current"
                check unrelated-record {fakebin / "launchctl-empty"} "$snapshot_empty"
                touch "$HOME/Library/LaunchAgents/{foreign}.host.a.plist"
                check unrelated-launchagent {fakebin / "launchctl-empty"} "$snapshot_empty"
                rm -f "$HOME/Library/LaunchAgents/{foreign}.host.a.plist"
                touch "$HOME/Library/LaunchAgents/{namespace}.host.a.plist"
                check current-launchagent {fakebin / "launchctl-empty"} "$snapshot_empty"
                rm -f "$HOME/Library/LaunchAgents/{namespace}.host.a.plist"
                check malformed-service {fakebin / "launchctl-broken"} "$snapshot_empty"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"unrelated-service-exit=1 kind=\n", result.stdout)
        self.assertIn(f"current-service-exit=0 kind=service\n", result.stdout)
        self.assertIn(f"current-record-exit=0 kind=service-record\n", result.stdout)
        self.assertIn(f"unrelated-record-exit=1 kind=\n", result.stdout)
        self.assertIn(f"unrelated-launchagent-exit=1 kind=\n", result.stdout)
        self.assertIn(f"current-launchagent-exit=0 kind=launchagents\n", result.stdout)
        self.assertIn(f"malformed-service-exit=2 kind=\n", result.stdout)

    def test_cleanup_record_history_requires_exact_identity_and_disabled_disposition(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            namespace = "org.muxhaven.test.hostlayout.run"
            label = f"{namespace}.host.a"
            bundle = f"{namespace}.runtime.a"
            plist = f"{label}.plist"
            relative_url = f"Contents/Library/LaunchAgents/{plist}"
            preserved_url = (
                f"{root}/preserved/A.app/Contents/Library/LaunchAgents/{plist}"
            )
            own_uid = os.geteuid()

            def snapshot(*, record: str) -> str:
                return native_dump([(own_uid, [record])])

            cases = {
                "absent": snapshot(record=native_item(1, "8.org.example.unrelated")),
                "disabled-history": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent=f"2.{bundle}", url=relative_url,
                        disposition="[disabled, allowed, notified] (0xa)",
                        record_type="agent (0x8)",
                    )
                ),
                "disabled-not-notified": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent=f"2.{bundle}", url=relative_url,
                        disposition="[disabled, allowed, not notified] (0x2)",
                        record_type="agent (0x8)",
                    )
                ),
                "controlled-preserved-url": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent=f"2.{bundle}", url=preserved_url,
                        disposition="[disabled, allowed, notified] (0xa)",
                        record_type="agent (0x8)",
                    )
                ),
                "enabled": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent=f"2.{bundle}", url=relative_url,
                        disposition="[enabled, allowed, notified] (0xb)",
                        record_type="agent (0x8)",
                    )
                ),
                "disabled-notified-enabled-flags": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent=f"2.{bundle}", url=relative_url,
                        disposition="[disabled, allowed, notified] (0xb)",
                        record_type="agent (0x8)",
                    )
                ),
                "disabled-notified-unknown-flags": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent=f"2.{bundle}", url=relative_url,
                        disposition="[disabled, allowed, notified] (0xff)",
                        record_type="agent (0x8)",
                    )
                ),
                "disabled-notified-not-notified-flags": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent=f"2.{bundle}", url=relative_url,
                        disposition="[disabled, allowed, notified] (0x2)",
                        record_type="agent (0x8)",
                    )
                ),
                "disabled-not-notified-notified-flags": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent=f"2.{bundle}", url=relative_url,
                        disposition="[disabled, allowed, not notified] (0xa)",
                        record_type="agent (0x8)",
                    )
                ),
                "missing-disposition": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent=f"2.{bundle}", url=relative_url,
                        disposition=None, record_type="agent (0x8)",
                    )
                ),
                "duplicate-disposition": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent=f"2.{bundle}", url=relative_url,
                        disposition="[disabled, allowed, notified] (0xa)",
                        record_type="agent (0x8)",
                        extra="                 Disposition: [disabled, allowed, notified] (0xa)",
                    )
                ),
                "missing-parent": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent=None, url=relative_url,
                        disposition="[disabled, allowed, notified] (0xa)",
                        record_type="agent (0x8)",
                    )
                ),
                "foreign-parent": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent="2.org.example.foreign", url=relative_url,
                        disposition="[disabled, allowed, notified] (0xa)",
                        record_type="agent (0x8)",
                    )
                ),
                "missing-url": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent=f"2.{bundle}", url=None,
                        disposition="[disabled, allowed, notified] (0xa)",
                        record_type="agent (0x8)",
                    )
                ),
                "foreign-url": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent=f"2.{bundle}",
                        url="/tmp/old/A.app/Contents/Library/LaunchAgents/MuxHavenHost.plist",
                        disposition="[disabled, allowed, notified] (0xa)",
                        record_type="agent (0x8)",
                    )
                ),
                "duplicate-url": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent=f"2.{bundle}", url=relative_url,
                        disposition="[disabled, allowed, notified] (0xa)",
                        record_type="agent (0x8)",
                        extra=f"                 URL: {relative_url}",
                    )
                ),
                "unknown-type": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent=f"2.{bundle}", url=relative_url,
                        disposition="[disabled, allowed, notified] (0xa)",
                        record_type="mystery (0x99)",
                    )
                ),
                "missing-identifier": snapshot(
                    record=native_item(
                        1, None, parent=f"2.{bundle}", url=relative_url,
                        disposition="[disabled, allowed, notified] (0xa)",
                        record_type="agent (0x8)",
                    )
                ),
                "duplicate-identifier": snapshot(
                    record=native_item(
                        1, f"8.{label}", parent=f"2.{bundle}", url=relative_url,
                        disposition="[disabled, allowed, notified] (0xa)",
                        record_type="agent (0x8)",
                        extra=f"                 Identifier: 8.{label}",
                    )
                ),
            }
            paths = {}
            for name, text in cases.items():
                path = root / name
                path.write_text(text)
                paths[name] = path
            body = "\n".join(
                f"""
                snapshot=$(cat {paths[name]})
                cleanup_record_state a "$snapshot"
                printf '{name}-exit=%s result=%s reason=%s\\n' "$?" "$cleanup_record_state_result" "$cleanup_record_state_reason"
                """
                for name in cases
            )
            result = self.run_harness(
                f"""
                namespace={namespace}
                desktop={root}/desktop
                preserved={root}/preserved
                a_bundle={bundle}
                a_label={label}
                a_plist={plist}
                {body}
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("absent-exit=0 result=absent", result.stdout)
        self.assertIn("disabled-history-exit=0 result=retained-history", result.stdout)
        self.assertIn("disabled-not-notified-exit=0 result=retained-history", result.stdout)
        self.assertIn("controlled-preserved-url-exit=0 result=retained-history", result.stdout)
        for name in (
            "enabled",
            "disabled-notified-enabled-flags",
            "disabled-notified-unknown-flags",
            "disabled-notified-not-notified-flags",
            "disabled-not-notified-notified-flags",
            "missing-disposition",
            "duplicate-disposition",
            "missing-parent",
            "foreign-parent",
            "missing-url",
            "foreign-url",
            "duplicate-url",
            "unknown-type",
            "missing-identifier",
            "duplicate-identifier",
        ):
            self.assertRegex(result.stdout, rf"(?m)^{name}-exit=1 result= reason=\S")

    def test_record_url_known_production_layout_requires_exact_published_path(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            key = "0" * 52 + "0123456789ab"
            other_key = "0" * 52 + "ba9876543210"
            namespace = "org.muxhaven.test.hostlayout.0123456789ab"
            label = f"{namespace}.host.{key}"
            plist = f"{label}.plist"
            published = root / "Runtimes" / key / "MuxHavenHostRuntime.app"
            plist_relative = f"Contents/Library/LaunchAgents/{plist}"
            published_url = f"{published}/{plist_relative}"
            checks = {
                "relative": (plist_relative, 0),
                "published-absolute": (published_url, 0),
                "published-file": (f"file://{published_url}", 0),
                "neighbor-key": (
                    f"{root}/Runtimes/{other_key}/MuxHavenHostRuntime.app/{plist_relative}",
                    1,
                ),
                "published-neighbor-app": (
                    f"{published}.old/{plist_relative}",
                    1,
                ),
                "desktop-layout": (
                    f"{root}/desktop/Contents/Runtimes/A.app/{plist_relative}",
                    1,
                ),
                "preserved-layout": (
                    f"{root}/preserved/A.app/{plist_relative}",
                    1,
                ),
                "foreign-plist": ("Contents/Library/LaunchAgents/org.example.foreign.plist", 1),
                "foreign-file": (
                    f"file://{root}/Runtimes/{other_key}/MuxHavenHostRuntime.app/{plist_relative}",
                    1,
                ),
            }
            body = "\n".join(
                f"""
                record_url_known a "{url}"
                printf '{name}-exit=%s\\n' "$?"
                """
                for name, (url, _) in checks.items()
            )
            result = self.run_harness(
                f"""
                layout=production-layout
                production_published={published}
                desktop={root}/desktop
                preserved={root}/preserved
                a_bundle={namespace}.hostruntime.{key}
                a_label={label}
                a_plist={plist}
                {body}
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for name, (_, expected) in checks.items():
            self.assertIn(f"{name}-exit={expected}", result.stdout)

    def test_cleanup_owner_evidence_rejects_each_incomplete_lifecycle(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            namespace = "org.muxhaven.test.hostlayout.run"
            a_label = f"{namespace}.host.a"
            a_bundle = f"{namespace}.runtime.a"
            a_plist = f"{a_label}.plist"
            b_label = f"{namespace}.host.b"
            b_bundle = f"{namespace}.runtime.b"
            b_plist = f"{b_label}.plist"
            absent = root / "snapshot-absent"
            absent.write_text(
                native_dump([(os.geteuid(), [native_item(1, "8.org.example.unrelated")])])
            )
            history = root / "snapshot-history"
            history.write_text(
                native_dump(
                    [
                        (
                            os.geteuid(),
                            [
                                native_item(
                                    1,
                                    f"8.{b_label}",
                                    parent=f"2.{b_bundle}",
                                    url=f"Contents/Library/LaunchAgents/{b_plist}",
                                    disposition="[disabled, allowed, notified] (0xa)",
                                    record_type="agent (0x8)",
                                )
                            ],
                        )
                    ]
                )
            )
            preserved = root / "preserved"
            fixture = preserved / "B.app/Contents/MacOS/hostlayout-fixture"
            fixture.parent.mkdir(parents=True)
            fixture.write_text(
                """#!/bin/bash
set -u
if test -n "${STATUS_RAW+x}"; then
    printf '%s' "$STATUS_RAW"
    exit "${STATUS_RC:-0}"
fi
printf 'bundle-id=%s\\n' "${STATUS_BUNDLE:-}"
printf 'label=%s\\n' "${STATUS_LABEL:-}"
printf 'plist-name=%s\\n' "${STATUS_PLIST:-}"
printf 'host-id=%s\\n' "${STATUS_HOST:-}"
test "${STATUS_OMIT_RESULT:-0}" = 1 || printf 'result=%s\\n' "${STATUS_RESULT:-}"
test "${STATUS_OMIT_AFTER:-0}" = 1 || printf 'status-after=%s\\n' "${STATUS_AFTER:-}"
test "${STATUS_DUPLICATE_RESULT:-0}" = 1 && printf 'result=%s\\n' "${STATUS_RESULT:-}"
exit "${STATUS_RC:-0}"
"""
            )
            fixture.chmod(0o755)
            self.fake(fakebin, "launchctl-absent", "exit 113\n")
            self.fake(fakebin, "launchctl-present", "exit 0\n")
            self.fake(fakebin, "pgrep-absent", "exit 1\n")
            self.fake(fakebin, "pgrep-present", "printf '4242\\n'\n")
            self.fake(fakebin, "ps-present", "cat \"$FAKE_OWNER_ROOT/cmd/4242\"\n")
            result = self.run_harness(
                f"""
                namespace={namespace}
                root={root}
                desktop={root}/desktop
                preserved={preserved}
                a_bundle={a_bundle}
                a_label={a_label}
                a_plist={a_plist}
                b_bundle={b_bundle}
                b_label={b_label}
                b_plist={b_plist}
                a_host_id=expected-a
                b_host_id=expected-b
                inspect_login_items=1
                evidence=$root/evidence
                mkdir -p "$evidence"
                chmod 700 "$evidence"
                export FAKE_OWNER_ROOT={root}
                snapshot_absent=$(cat {absent})
                snapshot_history=$(cat {history})
                mkdir -p "$HOME/Library/LaunchAgents" "$root/pids" "$root/cmd"
                good_out=$(printf 'bundle-id=%s\\nlabel=%s\\nplist-name=%s\\nhost-id=%s\\nresult=unregistered\\nstatus-after=not-registered\\n' \
                    "$b_bundle" "$b_label" "$b_plist" "$b_host_id")
                not_found_out=$(printf 'bundle-id=%s\\nlabel=%s\\nplist-name=%s\\nhost-id=%s\\nresult=not-found\\nstatus-after=not-registered\\n' \
                    "$b_bundle" "$b_label" "$b_plist" "$b_host_id")
                enabled_out=$(printf 'bundle-id=%s\\nlabel=%s\\nplist-name=%s\\nhost-id=%s\\nresult=unregistered\\nstatus-after=enabled\\n' \
                    "$b_bundle" "$b_label" "$b_plist" "$b_host_id")
                missing_identity_out=$(printf 'result=unregistered\\nstatus-after=not-registered\\n')
                duplicate_result_out=$(printf 'bundle-id=%s\\nlabel=%s\\nplist-name=%s\\nhost-id=%s\\nresult=unregistered\\nresult=unregistered\\nstatus-after=not-registered\\n' \
                    "$b_bundle" "$b_label" "$b_plist" "$b_host_id")
                reset_status() {{
                    launchctl_bin=$FAKEBIN/launchctl-absent
                    pgrep_bin=$FAKEBIN/pgrep-absent
                    ps_bin=$FAKEBIN/ps
                    STATUS_BUNDLE=$b_bundle STATUS_LABEL=$b_label STATUS_PLIST=$b_plist STATUS_HOST=$b_host_id
                    STATUS_RESULT=observed STATUS_AFTER=not-registered
                    unset STATUS_RAW STATUS_RC STATUS_OMIT_RESULT STATUS_OMIT_AFTER STATUS_DUPLICATE_RESULT
                    export STATUS_BUNDLE STATUS_LABEL STATUS_PLIST STATUS_HOST STATUS_RESULT STATUS_AFTER
                    rm -f "$HOME/Library/LaunchAgents/$b_label.plist" "$root/pids/4242.pid" "$root/cmd/4242"
                }}
                check() {{
                    name=$1 snapshot=$2 out=$3
                    verify_cleanup_owner b "$snapshot" "$out" >/dev/null
                    printf '%s-exit=%s\\n' "$name" "$?"
                }}
                reset_status
                check absent-good "$snapshot_absent" "$good_out"
                check history-good "$snapshot_history" "$good_out"
                check history-no-unregister "$snapshot_history" ""
                check unregister-not-found "$snapshot_absent" "$not_found_out"
                check unregister-enabled "$snapshot_absent" "$enabled_out"
                check unregister-missing-identity "$snapshot_absent" "$missing_identity_out"
                check unregister-duplicate-result "$snapshot_absent" "$duplicate_result_out"
                reset_status
                STATUS_RESULT=not-found
                STATUS_RC=1
                export STATUS_RESULT STATUS_RC
                check status-not-found "$snapshot_absent" "$good_out"
                printf 'status-not-found-receipt-exit=%s\\n' \
                    "$(sed -n '1s/^exit=//p' "$evidence/b-cleanup-status.txt")"
                printf 'status-not-found-receipt-result=%s\\n' \
                    "$(sed -n 's/^result=//p' "$evidence/b-cleanup-status.txt")"
                reset_status
                STATUS_AFTER=requires-approval
                export STATUS_AFTER
                check status-approval "$snapshot_absent" "$good_out"
                reset_status
                STATUS_AFTER=enabled
                export STATUS_AFTER
                check status-enabled "$snapshot_absent" "$good_out"
                reset_status
                STATUS_AFTER=unknown
                export STATUS_AFTER
                check status-unknown "$snapshot_absent" "$good_out"
                reset_status
                STATUS_OMIT_RESULT=1
                export STATUS_OMIT_RESULT
                check status-missing-result "$snapshot_absent" "$good_out"
                reset_status
                STATUS_OMIT_AFTER=1
                export STATUS_OMIT_AFTER
                check status-missing-after "$snapshot_absent" "$good_out"
                reset_status
                STATUS_DUPLICATE_RESULT=1
                export STATUS_DUPLICATE_RESULT
                check status-duplicate-result "$snapshot_absent" "$good_out"
                reset_status
                STATUS_BUNDLE=org.example.foreign
                export STATUS_BUNDLE
                check status-foreign-bundle "$snapshot_absent" "$good_out"
                reset_status
                STATUS_LABEL=org.example.foreign.host
                export STATUS_LABEL
                check status-foreign-label "$snapshot_absent" "$good_out"
                reset_status
                STATUS_PLIST=foreign.plist
                export STATUS_PLIST
                check status-foreign-plist "$snapshot_absent" "$good_out"
                reset_status
                STATUS_HOST=foreign-host
                export STATUS_HOST
                check status-foreign-host "$snapshot_absent" "$good_out"
                reset_status
                launchctl_bin=$FAKEBIN/launchctl-present
                check job-present "$snapshot_absent" "$good_out"
                reset_status
                printf '%s\\n' 4242 > "$root/pids/4242.pid"
                printf '%s serve --plist-name %s --marker %s\\n' \
                    "$preserved/B.app/Contents/MacOS/hostlayout-fixture" "$b_plist" "$root/state/b.json" \
                    > "$root/cmd/4242"
                pgrep_bin=$FAKEBIN/pgrep-present
                ps_bin=$FAKEBIN/ps-present
                check process-present "$snapshot_absent" "$good_out"
                reset_status
                touch "$HOME/Library/LaunchAgents/$b_label.plist"
                check launchagent-present "$snapshot_absent" "$good_out"
                reset_status
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for name in ("absent-good", "history-good"):
            self.assertIn(f"{name}-exit=0", result.stdout)
        self.assertIn("status-not-found-receipt-exit=1", result.stdout)
        self.assertIn("status-not-found-receipt-result=not-found", result.stdout)
        for name in (
            "history-no-unregister",
            "unregister-not-found",
            "unregister-enabled",
            "unregister-missing-identity",
            "unregister-duplicate-result",
            "status-not-found",
            "status-approval",
            "status-enabled",
            "status-unknown",
            "status-missing-result",
            "status-missing-after",
            "status-duplicate-result",
            "status-foreign-bundle",
            "status-foreign-label",
            "status-foreign-plist",
            "status-foreign-host",
            "job-present",
            "process-present",
            "launchagent-present",
        ):
            self.assertIn(f"{name}-exit=1", result.stdout)

    def test_cleanup_without_a_registration_attempt_issues_no_inventory(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            result = self.run_harness(
                """
                layout=versioned
                a_registration_attempted=0
                b_registration_attempted=0
                verify_cleanup
                printf 'cleanup-exit=%s\\n' "$?"
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("cleanup-exit=0", result.stdout)
        self.assert_no_sensitive_attempt(root)

    def test_unregister_attempt_requires_explicit_not_registered_acknowledgment(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            preserved = root / "preserved"
            fixture = preserved / "A.app/Contents/MacOS/hostlayout-fixture"
            fixture.parent.mkdir(parents=True)
            fixture.write_text("#!/bin/bash\ncat \"$UNREG_FILE\"\n")
            fixture.chmod(0o755)
            outputs = {
                "unregistered": "result=unregistered\nstatus-after=not-registered\n",
                "already": "result=already-unregistered\nstatus-after=not-registered\n",
                "not-found-after": "result=already-unregistered\nstatus-after=not-found\n",
                "not-found-result": "result=not-found\nstatus-after=not-registered\n",
                "enabled-after": "result=unregistered\nstatus-after=enabled\n",
                "error": "result=error\nstatus-after=not-registered\n",
                "missing-after": "result=already-unregistered\n",
                "duplicate-result": "result=already-unregistered\nresult=already-unregistered\nstatus-after=not-registered\n",
            }
            paths = {}
            for name, output in outputs.items():
                path = root / name
                path.write_text(output)
                paths[name] = path
            body = "\n".join(
                f"""
                UNREG_FILE={paths[name]}
                export UNREG_FILE
                unregister_attempt a
                printf '{name}-exit=%s\\n' "$?"
                """
                for name in outputs
            )
            result = self.run_harness(
                f"""
                layout=versioned
                root={root}
                preserved={preserved}
                a_bundle=org.muxhaven.test.hostlayout.run.runtime.a
                a_label=org.muxhaven.test.hostlayout.run.host.a
                a_plist=org.muxhaven.test.hostlayout.run.host.a.plist
                a_registration_attempted=1
                {body}
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for name in ("unregistered", "already"):
            self.assertIn(f"{name}-exit=0", result.stdout)
        for name in (
            "not-found-after",
            "not-found-result",
            "enabled-after",
            "error",
            "missing-after",
            "duplicate-result",
        ):
            self.assertIn(f"{name}-exit=1", result.stdout)

    def test_versioned_driver_retains_exact_disabled_history_without_repeating_cleanup(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            result = self.run_driver("versioned", root, {"FAKE_HISTORY": "1"})
            calls = self.sfltool_invocations(result)
            fixture_calls = (
                result.counters / "fixture-invocations"  # type: ignore[attr-defined]
            ).read_text().splitlines()
            run_root = root / "run"
            preserved = run_root.exists()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("GATE PASS: versioned layout, 0 failed assertions", result.stdout)
        self.assertIn("record=retained-history", result.stdout)
        self.assertIn("cleanup=services-unregistered history=retained-disabled", result.stdout)
        self.assertTrue(preserved, "a retained-history success must preserve its root")
        self.assertEqual(len(calls), 5, "\n".join(calls))
        unregisters = [line for line in fixture_calls if " unregister " in line]
        statuses = [line for line in fixture_calls if " status " in line]
        self.assertEqual(len(unregisters), 2, "\n".join(fixture_calls))
        self.assertEqual(len(statuses), 7, "\n".join(fixture_calls))

    def test_production_layout_driver_retains_exact_disabled_history_without_repeating_cleanup(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            result = self.run_driver(
                "production-layout",
                root,
                {"FAKE_HISTORY": "1", "FAKE_HISTORY_URL_MODE": "absolute"},
            )
            calls = self.sfltool_invocations(result)
            fixture_calls = (
                result.counters / "fixture-invocations"  # type: ignore[attr-defined]
            ).read_text().splitlines()
            run_root = root / "run"
            preserved = run_root.exists()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(
            "PRODUCTION LAYOUT PASS: same-key reuse, zero registration mutations",
            result.stdout,
        )
        self.assertIn("record=retained-history", result.stdout)
        self.assertIn("cleanup=services-unregistered history=retained-disabled", result.stdout)
        self.assertTrue(preserved, "a retained-history success must preserve its root")
        self.assertEqual(len(calls), 4, "\n".join(calls))
        unregisters = [line for line in fixture_calls if " unregister " in line]
        statuses = [line for line in fixture_calls if " status " in line]
        self.assertEqual(len(unregisters), 1, "\n".join(fixture_calls))
        self.assertEqual(len(statuses), 2, "\n".join(fixture_calls))

    def test_legacy_driver_assesses_shared_key_once_and_retains_history(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            result = self.run_driver("legacy", root, {"FAKE_HISTORY": "1"})
            calls = self.sfltool_invocations(result)
            fixture_calls = (
                result.counters / "fixture-invocations"  # type: ignore[attr-defined]
            ).read_text().splitlines()
            run_root = root / "run"
            preserved = run_root.exists()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(
            "LEGACY CONTROL: singleton layout failed only the expected isolation assertions",
            result.stdout,
        )
        self.assertIn("record=retained-history", result.stdout)
        self.assertIn("cleanup=services-unregistered history=retained-disabled", result.stdout)
        self.assertTrue(preserved, "a retained-history success must preserve its root")
        self.assertEqual(len(calls), 3, "\n".join(calls))
        unregisters = [line for line in fixture_calls if " unregister " in line]
        self.assertEqual(len(unregisters), 1, "\n".join(fixture_calls))

    def test_driver_ignores_unrelated_namespace_service_record_and_launchagent(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            foreign = "org.muxhaven.test.hostlayout.other"
            launch_agents = root / "home/Library/LaunchAgents"
            launch_agents.mkdir(parents=True)
            foreign_file = launch_agents / f"{foreign}.host.a.plist"
            foreign_file.write_text("foreign history\n")
            result = self.run_driver(
                "versioned", root, {"FAKE_FOREIGN_NAMESPACE": foreign}
            )
            foreign_still_present = foreign_file.exists()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("GATE PASS: versioned layout, 0 failed assertions", result.stdout)
        self.assertTrue(
            foreign_still_present,
            "an unrelated namespace's LaunchAgents file must not be cleaned up",
        )

    def test_legacy_control_requires_exact_isolation_failures(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            result = self.run_harness(
                """
                check() {
                    evaluate_control
                    printf 'control-exit=%s keys=%s general=%s\\n' \
                        "$?" "${isolation_failed_keys:-none}" "$((assertions_failed - isolation_failures))"
                }
                layout=legacy
                isolation_expected_keys='labels host-ids registrations'
                isolation_failed_keys='labels host-ids registrations'
                isolation_failures=3
                assertions_failed=3
                check
                # A missing isolation failure passes neither the key list nor counts.
                isolation_failed_keys='labels host-ids'
                isolation_failures=2
                assertions_failed=2
                check
                # An unrelated assertion fails the control even with the right keys.
                isolation_failed_keys=$isolation_expected_keys
                isolation_failures=3
                assertions_failed=4
                check
                # A different isolation key cannot stand in for an expected one.
                isolation_failed_keys='labels host-ids namespace'
                isolation_failures=3
                assertions_failed=4
                check
                layout=versioned
                isolation_failed_keys=
                isolation_failures=0
                assertions_failed=0
                check
                isolation_failed_keys='labels'
                isolation_failures=1
                assertions_failed=1
                check
                """,
                root,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("control-exit=0 keys=labels host-ids registrations general=0", result.stdout)
        self.assertIn("control-exit=1 keys=labels host-ids general=0", result.stdout)
        self.assertIn("control-exit=1 keys=labels host-ids registrations general=1", result.stdout)
        self.assertIn("control-exit=1 keys=labels host-ids namespace general=1", result.stdout)
        self.assertIn("control-exit=0 keys=none general=0", result.stdout)
        self.assertIn("control-exit=1 keys=labels general=0", result.stdout)

    def test_static_production_candidate_validates_signed_support_app_without_services(self) -> None:
        """The release candidate shape is validated statically; no service code runs."""
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fakebin = root / "bin"
            build_fakebin(fakebin)
            app = root / "MuxHavenHostRuntime.app"
            key = "0" * 52 + "123456789abc"
            namespace = "org.muxhaven.local.app"
            for relative in ("Contents/MacOS/muxhaven-host",
                             "Contents/Helpers/muxhaven-hook",
                             "Contents/Helpers/muxhaven-agent"):
                path = app / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("fixture\n")
            prompt = (app / "Contents/Resources/MuxHaven_MuxHavenIngress.bundle" /
                      "Contents/Resources/ClaudeAgentOrchestrationPrompt.md")
            prompt.parent.mkdir(parents=True)
            prompt.write_text("fixture prompt\n")
            (app / "Contents/Resources").mkdir(parents=True, exist_ok=True)
            (app / "Contents/Resources/host-build.json").write_text(
                json.dumps({"schema": 1, "inputsSchema": 1, "key": key}))
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": f"{namespace}.hostruntime.{key}",
                "CFBundleExecutable": "muxhaven-host",
                "CFBundlePackageType": "APPL",
                "LSMinimumSystemVersion": "26.0",
                "MuxHavenDeploymentNamespace": namespace,
            }))
            agents = app / "Contents/Library/LaunchAgents"
            agents.mkdir(parents=True)
            label = f"{namespace}.host.{key}"
            (agents / f"{label}.plist").write_bytes(plistlib.dumps({
                "Label": label,
                "BundleProgram": "Contents/MacOS/muxhaven-host",
                "ProgramArguments": ["muxhaven-host", "--namespace", namespace],
            }))
            codesign_log = root / "codesign-log"
            self.fake(
                fakebin,
                "codesign",
                f"printf '%s\\n' \"$*\" >> {codesign_log}\nexit 0\n",
            )
            result = subprocess.run(
                ["/bin/bash", str(SCRIPT),
                 "--layout", "production-candidate", "--candidate", str(app)],
                capture_output=True, text=True, timeout=60,
                env={
                    "PATH": str(fakebin),
                    "HOME": str(root / "home"),
                    "TMPDIR": str(root),
                    "python_bin": "/usr/bin/python3",
                    "codesign_bin": str(fakebin / "codesign"),
                    "plutil_bin": str(fakebin / "plutil"),
                    "launchctl_bin": str(fakebin / "launchctl"),
                    "sfltool_bin": str(fakebin / "sfltool"),
                    "pgrep_bin": str(fakebin / "pgrep"),
                    "ps_bin": str(fakebin / "ps"),
                    "security_bin": str(fakebin / "security"),
                    "xcrun_bin": str(fakebin / "xcrun"),
                },
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("STATIC CANDIDATE PASS", result.stdout)
            self.assertIn("registration=NOT RUN", result.stdout)
            self.assertIn("status=NOT RUN", result.stdout)
            self.assertIn("unregister=NOT RUN", result.stdout)
            calls = codesign_log.read_text().splitlines()
            self.assertEqual(len(calls), 1, calls)
            self.assertIn("--verify", calls[0])
            self.assertIn("--deep", calls[0])
            self.assertIn("--strict", calls[0])

            # A different build key or namespace is rejected before any service code.
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": f"{namespace}.hostruntime.{'b' * 64}",
                "CFBundleExecutable": "muxhaven-host",
                "CFBundlePackageType": "APPL",
                "LSMinimumSystemVersion": "26.0",
                "MuxHavenDeploymentNamespace": namespace,
            }))
            result = subprocess.run(
                ["/bin/bash", str(SCRIPT),
                 "--layout", "production-candidate", "--candidate", str(app)],
                capture_output=True, text=True, timeout=60,
                env={"PATH": str(fakebin), "HOME": str(root / "home"), "TMPDIR": str(root),
                     "python_bin": "/usr/bin/python3",
                     "codesign_bin": str(fakebin / "codesign"),
                     "plutil_bin": str(fakebin / "plutil"),
                     "launchctl_bin": str(fakebin / "launchctl"),
                     "sfltool_bin": str(fakebin / "sfltool"),
                     "pgrep_bin": str(fakebin / "pgrep"),
                     "ps_bin": str(fakebin / "ps"),
                     "security_bin": str(fakebin / "security"),
                     "xcrun_bin": str(fakebin / "xcrun")},
            )
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("candidate support app shape is invalid", result.stderr)

class FixtureMarkerModeTests(unittest.TestCase):
    """Runs only the fixture's marker-only ``serve`` branch in a private bundle.

    ``serve`` returns before ``SMAppService.agent(plistName:)`` is constructed, so
    no service registration, launchd connection or approval exists on this path.
    The process is started in its own session and killed as a group afterwards.
    """

    @staticmethod
    def compile_fixture(binary: Path) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [
                "/usr/bin/xcrun", "swiftc", "-swift-version", "6", "-O",
                str(FIXTURE_SOURCE), "-o", str(binary),
            ],
            capture_output=True,
            text=True,
            timeout=180,
        )

    @staticmethod
    def make_bundle(
        binary: Path,
        app: Path,
        label: str,
        marker: Path,
        *,
        bundle_id: str = "org.muxhaven.test.hostlayout.mode.runtime.a",
        executable_name: str = "hostlayout-fixture",
        namespace_only: bool = False,
        agent_label: str | None = None,
    ) -> None:
        agent_label = agent_label or label
        (app / "Contents/MacOS").mkdir(parents=True)
        (app / "Contents/Library/LaunchAgents").mkdir(parents=True)
        shutil.copy2(binary, app / "Contents/MacOS" / executable_name)
        (app / "Contents/Info.plist").write_text(
            textwrap.dedent(
                f"""\
                <?xml version="1.0" encoding="UTF-8"?>
                <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                <plist version="1.0"><dict>
                <key>CFBundleIdentifier</key><string>{bundle_id}</string>
                <key>CFBundleExecutable</key><string>{executable_name}</string>
                <key>CFBundleName</key><string>HostLayoutFixture</string>
                <key>CFBundlePackageType</key><string>APPL</string>
                <key>CFBundleShortVersionString</key><string>1</string>
                <key>CFBundleVersion</key><string>1</string>
                <key>LSMinimumSystemVersion</key><string>13.0</string>
                </dict></plist>
                """
            )
        )
        if namespace_only:
            namespace = label.rsplit(".host.", 1)[0]
            program_arguments = (
                f"<string>{executable_name}</string><string>--namespace</string>"
                f"<string>{namespace}</string>"
            )
            environment = (
                "<key>EnvironmentVariables</key><dict>"
                "<key>MUXHAVEN_FIXTURE_MARKER</key>"
                f"<string>{marker}</string></dict>"
            )
        else:
            program_arguments = (
                f"<string>{executable_name}</string><string>serve</string>"
                f"<string>--plist-name</string><string>{agent_label}.plist</string>"
                f"<string>--marker</string><string>{marker}</string>"
            )
            environment = ""
        (app / "Contents/Library/LaunchAgents" / f"{agent_label}.plist").write_text(
            textwrap.dedent(
                f"""\
                <?xml version="1.0" encoding="UTF-8"?>
                <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                <plist version="1.0"><dict>
                <key>Label</key><string>{agent_label}</string>
                <key>BundleProgram</key><string>Contents/MacOS/{executable_name}</string>
                <key>ProgramArguments</key><array>{program_arguments}</array>
                {environment}
                <key>RunAtLoad</key><true/>
                </dict></plist>
                """
            )
        )

    def test_marker_is_created_0600_under_a_hostile_umask(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            binary = root / "hostlayout-fixture"
            compile_result = self.compile_fixture(binary)
            self.assertEqual(compile_result.returncode, 0, compile_result.stderr)
            # sandbox-exec matches canonical paths only; /var is a symlink to /private/var.
            marker = (root / "a.json").resolve()
            label = "org.muxhaven.test.hostlayout.mode.host.a"
            app = root / "A.app"
            self.make_bundle(binary, app, label, marker)
            sandbox = root / "profile.sb"
            # Deny post-creation mode changes for the marker path. A marker that is
            # published with a broad creation mode and narrowed afterwards fails
            # here; one created 0600 and renamed into place does not need the call.
            sandbox.write_text(
                "(version 1)\n(allow default)\n"
                f'(deny file-write-mode (literal "{marker}"))\n'
            )
            environment = {
                "HOME": str(root),
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "TMPDIR": str(root),
            }
            previous_umask = os.umask(0o000)
            try:
                process = subprocess.Popen(
                    [
                        "/usr/bin/sandbox-exec", "-f", str(sandbox),
                        str(app / "Contents/MacOS/hostlayout-fixture"), "serve",
                        "--plist-name", f"{label}.plist", "--marker", str(marker),
                    ],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    env=environment,
                    start_new_session=True,
                )
                for _ in range(200):
                    if marker.exists():
                        break
                    time.sleep(0.05)
                self.assertTrue(marker.exists(), "the serve branch wrote no marker")
                mode = marker.stat().st_mode & 0o777
            finally:
                os.umask(previous_umask)
                # Never signal a group that is no longer this fixture's: check the
                # process is still running before killing its session.
                if process.poll() is None:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except OSError:
                        process.kill()
                stdout, stderr = process.communicate(timeout=20)
        self.assertEqual(mode, 0o600, f"marker creation mode was {oct(mode)}; {stdout}{stderr}")
        self.assertNotIn("result=error", stdout)

    def test_namespace_only_agent_grammar_uses_real_serve_parser_and_keeps_guards(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            binary = root / "fixture"
            compile_result = self.compile_fixture(binary)
            self.assertEqual(compile_result.returncode, 0, compile_result.stderr)
            namespace = "org.muxhaven.test.hostlayout.mode"
            label = f"{namespace}.host.a"
            marker = (root / "a.json").resolve()
            app = root / "MuxHavenHostRuntime.app"
            self.make_bundle(
                binary,
                app,
                label,
                marker,
                bundle_id=f"{namespace}.hostruntime.{'0' * 52}0123456789ab",
                executable_name="muxhaven-host",
                namespace_only=True,
            )
            environment = {
                "HOME": str(root),
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "TMPDIR": str(root),
                "MUXHAVEN_FIXTURE_MARKER": str(marker),
            }
            process = subprocess.Popen(
                [str(app / "Contents/MacOS/muxhaven-host"), "--namespace", namespace],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                env=environment,
                start_new_session=True,
            )
            captured: tuple[str, str] | None = None
            try:
                for _ in range(200):
                    if marker.exists() or process.poll() is not None:
                        break
                    time.sleep(0.05)
                if not marker.exists() and process.poll() is not None:
                    captured = process.communicate(timeout=20)
                output = "".join(captured or ("", ""))
                self.assertTrue(
                    marker.exists(),
                    f"namespace-only serve wrote no marker; {output}",
                )
            finally:
                if process.poll() is None:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except OSError:
                        process.kill()
                if captured is None:
                    captured = process.communicate(timeout=20)
            stdout, stderr = captured
            marker_data = json.loads(marker.read_text())
            self.assertEqual(
                marker_data["bundleID"],
                f"{namespace}.hostruntime.{'0' * 52}0123456789ab",
            )
            self.assertEqual(marker_data["label"], label)
            self.assertNotIn("result=invalid", stdout, stderr)

            marker.unlink()
            wrong_namespace = subprocess.run(
                [str(app / "Contents/MacOS/muxhaven-host"), "--namespace", "org.muxhaven.local.app"],
                capture_output=True,
                text=True,
                env=environment,
                timeout=20,
            )
            self.assertEqual(wrong_namespace.returncode, 2, wrong_namespace.stdout + wrong_namespace.stderr)
            self.assertIn("result=invalid", wrong_namespace.stdout)
            self.assertIn("namespace-outside-test-namespace", wrong_namespace.stdout)
            self.assertFalse(marker.exists(), "a foreign namespace still wrote its marker")

            foreign = root / "Foreign.app"
            self.make_bundle(
                binary,
                foreign,
                label,
                marker,
                executable_name="muxhaven-host",
                namespace_only=True,
                agent_label="org.example.foreign",
            )
            foreign_plist = subprocess.run(
                [str(foreign / "Contents/MacOS/muxhaven-host"), "--namespace", namespace],
                capture_output=True,
                text=True,
                env=environment,
                timeout=20,
            )
            self.assertEqual(foreign_plist.returncode, 2, foreign_plist.stdout + foreign_plist.stderr)
            self.assertIn("result=invalid", foreign_plist.stdout)
            self.assertIn("plist-name-outside-test-namespace", foreign_plist.stdout)
            self.assertFalse(marker.exists(), "a foreign owning plist still wrote its marker")


if __name__ == "__main__":
    unittest.main()
