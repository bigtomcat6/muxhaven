#!/bin/bash
set -euo pipefail
# Stage a SwiftPM resource bundle in the native macOS directory layout used by
# the signed support app and the desktop app.
#
# SwiftPM's native backend emits resources at the bundle root (the flat layout),
# while Swift Build and Xcode emit Contents/Resources. The Host reads the
# orchestration prompt through Bundle.module, which can resolve either layout,
# but product packaging must publish one native shape for resource checks,
# relocation and signing.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
fail() { printf 'Refusing %s\n' "$*" >&2; exit 1; }
test "$(uname -s)" = Darwin || fail 'to stage a macOS Ingress resource bundle on another platform'
test ! -L "${BASH_SOURCE[0]}" || fail 'a symlinked Ingress bundle staging script'

source_bundle=
destination=
check_only=false
while (($#)); do
    case "$1" in
        --source) (($# >= 2)) || fail 'a missing --source value'; source_bundle=$2; shift 2 ;;
        --destination) (($# >= 2)) || fail 'a missing --destination value'; destination=$2; shift 2 ;;
        --check) check_only=true; shift ;;
        *) fail "unknown Ingress bundle staging option: $1" ;;
    esac
done
test -n "$source_bundle" || fail 'to provide --source'
if "$check_only"; then
    test -z "$destination" || fail 'both --check and --destination'
else
    test -n "$destination" || fail 'to provide --destination'
fi
case "$source_bundle" in /*) ;; *) fail "relative Ingress bundle source: $source_bundle" ;; esac
case "/$source_bundle/" in */../*|*/./*) fail "noncanonical Ingress bundle source: $source_bundle" ;; esac
test -d "$source_bundle" && test ! -L "$source_bundle" || fail "unsafe Ingress bundle source: $source_bundle"

# Validate the complete source tree before reading the prompt. No check below
# may follow a link out of the build product, and unsupported entries are not
# copied into the signed runtime.
entry=$(/usr/bin/find "$source_bundle" -type l -print -quit)
test -z "$entry" || fail "a symlinked Ingress bundle entry: $entry"
entry=$(/usr/bin/find "$source_bundle" ! -type f ! -type d -print -quit)
test -z "$entry" || fail "an unsupported Ingress bundle entry: $entry"

prompt=ClaudeAgentOrchestrationPrompt.md
layout=
if test -e "$source_bundle/Contents" || test -L "$source_bundle/Contents"; then
    test -d "$source_bundle/Contents" && test ! -L "$source_bundle/Contents" \
        || fail "unsafe Ingress bundle Contents: $source_bundle/Contents"
    test -d "$source_bundle/Contents/Resources" && test ! -L "$source_bundle/Contents/Resources" \
        || fail "a missing Ingress resource directory: $source_bundle/Contents/Resources"
    test -f "$source_bundle/Contents/Resources/$prompt" \
        && test ! -L "$source_bundle/Contents/Resources/$prompt" \
        || fail 'a missing agent orchestration prompt'
    test ! -e "$source_bundle/$prompt" && test ! -L "$source_bundle/$prompt" \
        || fail 'an ambiguous flat Ingress resource bundle'
    layout=native
else
    test -f "$source_bundle/$prompt" && test ! -L "$source_bundle/$prompt" \
        || fail 'a missing agent orchestration prompt'
    layout=flat
fi

if ! "$check_only"; then
    case "$destination" in /*) ;; *) fail "relative Ingress bundle destination: $destination" ;; esac
    case "/$destination/" in */../*|*/./*) fail "noncanonical Ingress bundle destination: $destination" ;; esac
    test -d "$(dirname "$destination")" && test ! -L "$(dirname "$destination")" \
        || fail "unsafe Ingress bundle destination parent: $(dirname "$destination")"
    test ! -e "$destination" && test ! -L "$destination" \
        || fail "to overwrite an existing Ingress bundle: $destination"

    if test "$layout" = native; then
        /usr/bin/ditto "$source_bundle" "$destination"
    else
        mkdir -m 700 "$destination" "$destination/Contents" "$destination/Contents/Resources"
        for item in "$source_bundle"/* "$source_bundle"/.[!.]* "$source_bundle"/..?*; do
            test -e "$item" || test -L "$item" || continue
            name=${item##*/}
            case "$name" in
                Info.plist) /bin/cp -p "$item" "$destination/Contents/Info.plist" ;;
                *) /usr/bin/ditto "$item" "$destination/Contents/Resources/$name" ;;
            esac
        done
    fi
    /bin/rm -rf "$destination/Contents/_CodeSignature"

    # The published bundle is always the native layout with a regular prompt.
    test -d "$destination/Contents/Resources" && test ! -L "$destination/Contents/Resources" \
        || fail "a missing staged Ingress resource directory: $destination/Contents/Resources"
    test -f "$destination/Contents/Resources/$prompt" \
        && test ! -L "$destination/Contents/Resources/$prompt" \
        || fail 'a missing staged agent orchestration prompt'
    entry=$(/usr/bin/find "$destination" -type l -print -quit)
    test -z "$entry" || fail "a symlinked staged Ingress bundle entry: $entry"
    entry=$(/usr/bin/find "$destination" ! -type f ! -type d -print -quit)
    test -z "$entry" || fail "an unsupported staged Ingress bundle entry: $entry"
fi
