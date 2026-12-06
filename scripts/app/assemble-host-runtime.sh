#!/bin/bash
set -euo pipefail
# Never pick up a project-local python, plutil or copy tool from the caller's PATH.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
fail() { printf 'Refusing %s\n' "$*" >&2; exit 1; }
test "$(uname -s)" = Darwin || fail 'to assemble a macOS Host runtime on another platform'
test ! -L "${BASH_SOURCE[0]}" || fail 'a symlinked Host runtime assembly script'
root=$(cd -P "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)

repository=
products=
output=
namespace=
settings=
manifest=
while (($#)); do
    case "$1" in
        --repository) (($# >= 2)) || fail 'a missing --repository value'; repository=$2; shift 2 ;;
        --products) (($# >= 2)) || fail 'a missing --products value'; products=$2; shift 2 ;;
        --output) (($# >= 2)) || fail 'a missing --output value'; output=$2; shift 2 ;;
        --namespace) (($# >= 2)) || fail 'a missing --namespace value'; namespace=$2; shift 2 ;;
        --settings) (($# >= 2)) || fail 'a missing --settings value'; settings=$2; shift 2 ;;
        --manifest) (($# >= 2)) || fail 'a missing --manifest value'; manifest=$2; shift 2 ;;
        *) fail "unknown Host runtime assembly option: $1" ;;
    esac
done
test -n "$repository" && test -n "$products" && test -n "$output" && test -n "$namespace" \
    || fail 'to provide --repository, --products, --output and --namespace'
test -n "$settings" || test -n "$manifest" || fail 'to provide --settings or --manifest'
test -z "$settings" || test -z "$manifest" || fail 'both --settings and --manifest'

case "$output" in /*) ;; *) fail "relative Host runtime output: $output" ;; esac
case "$output" in *.app) ;; *) fail "Host runtime output must end in .app: $output" ;; esac
case "/$output/" in */../*|*/./*) fail "noncanonical Host runtime output: $output" ;; esac
case "$repository" in /*) ;; *) fail "relative Host repository: $repository" ;; esac
case "$products" in /*) ;; *) fail "relative Host products: $products" ;; esac
test -d "$repository" && test ! -L "$repository" || fail "unsafe Host repository: $repository"
test -d "$products" && test ! -L "$products" || fail "unsafe Host products: $products"
test -d "$(dirname "$output")" && test ! -L "$(dirname "$output")" || fail "unsafe Host runtime parent: $(dirname "$output")"
test ! -e "$output" && test ! -L "$output" || fail "to overwrite an existing Host runtime: $output"
if [[ ! "$namespace" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$ ]]; then
    fail "invalid Host deployment namespace: $namespace"
fi
case "$namespace" in
    org.muxhaven.local.app|org.muxhaven.local.app.development) ;;
    *) fail "unexpected Host deployment namespace: $namespace" ;;
esac
test -x "$products/muxhaven-host" && test ! -L "$products/muxhaven-host" || fail 'a missing Host executable'
test -x "$products/muxhaven-hook" && test ! -L "$products/muxhaven-hook" || fail 'a missing hook executable'
test -x "$products/muxhaven-agent" && test ! -L "$products/muxhaven-agent" || fail 'a missing agent executable'
ingress_bundle="$products/MuxHaven_MuxHavenIngress.bundle"
test -d "$ingress_bundle" && test ! -L "$ingress_bundle" || fail 'a missing Ingress resource bundle'
/bin/bash "$root/scripts/app/stage-ingress-bundle.sh" --source "$ingress_bundle" --check
template_info="$root/scripts/app/HostRuntime-Info.plist"
template_agent="$root/scripts/app/MuxHavenHost.plist"
test -f "$template_info" && test ! -L "$template_info" || fail 'a missing Host runtime Info.plist template'
test -f "$template_agent" && test ! -L "$template_agent" || fail 'a missing Host agent template'
if test -n "$settings"; then test -f "$settings" && test ! -L "$settings" || fail "unsafe Host settings: $settings"; fi
if test -n "$manifest"; then test -f "$manifest" && test ! -L "$manifest" || fail "unsafe Host manifest: $manifest"; fi

mkdir -m 700 "$output"
mkdir -m 700 "$output/Contents" "$output/Contents/MacOS" "$output/Contents/Helpers" \
    "$output/Contents/Resources" "$output/Contents/Library" "$output/Contents/Library/LaunchAgents"
cp "$products/muxhaven-host" "$output/Contents/MacOS/muxhaven-host"
cp "$products/muxhaven-hook" "$output/Contents/Helpers/muxhaven-hook"
cp "$products/muxhaven-agent" "$output/Contents/Helpers/muxhaven-agent"
chmod 700 "$output/Contents/MacOS/muxhaven-host" "$output/Contents/Helpers/muxhaven-hook" \
    "$output/Contents/Helpers/muxhaven-agent"
/bin/bash "$root/scripts/app/stage-ingress-bundle.sh" \
    --source "$ingress_bundle" \
    --destination "$output/Contents/Resources/MuxHaven_MuxHavenIngress.bundle"
/usr/bin/find "$output/Contents/Resources/MuxHaven_MuxHavenIngress.bundle" -type d -exec /bin/chmod 700 {} +
/usr/bin/find "$output/Contents/Resources/MuxHaven_MuxHavenIngress.bundle" -type f -exec /bin/chmod 600 {} +
cp "$template_info" "$output/Contents/Info.plist"
chmod 600 "$output/Contents/Info.plist"

host_manifest="$output/Contents/Resources/host-build.json"
if test -n "$settings"; then
    /usr/bin/python3 "$root/scripts/app/host-build-manifest.py" \
        --repository "$repository" --settings "$settings" --output "$host_manifest" \
        || fail 'to generate the Host build manifest'
else
    cp "$manifest" "$host_manifest"
fi
chmod 600 "$host_manifest"
test "$(stat -f %z "$host_manifest")" -le 1048576 || fail 'an oversized Host build manifest'
key=$(/usr/bin/python3 - "$host_manifest" <<'PY'
import json, re, sys
with open(sys.argv[1], "r", encoding="utf-8") as source:
    manifest = json.load(source)
if manifest.get("schema") != 1 or manifest.get("inputsSchema") != 1:
    raise SystemExit("unsupported Host manifest schema")
key = manifest.get("key")
if not isinstance(key, str) or not re.fullmatch(r"[0-9a-f]{64}", key):
    raise SystemExit("invalid Host build key")
print(key)
PY
) || fail 'an invalid Host build manifest'

bundle_id="$namespace.hostruntime.$key"
label="$namespace.host.$key"
/usr/bin/python3 - "$output/Contents/Info.plist" "$bundle_id" "$namespace" <<'PY'
import plistlib, sys
path, bundle_id, namespace = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path, "rb") as source:
    info = plistlib.load(source)
info["CFBundleIdentifier"] = bundle_id
info["MuxHavenDeploymentNamespace"] = namespace
with open(path, "wb") as destination:
    plistlib.dump(info, destination, sort_keys=False)
PY
agent="$output/Contents/Library/LaunchAgents/$label.plist"
cp "$template_agent" "$agent"
/usr/bin/python3 - "$agent" "$label" "$namespace" <<'PY'
import plistlib, sys
path, label, namespace = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path, "rb") as source:
    agent = plistlib.load(source)
agent["Label"] = label
agent["BundleProgram"] = "Contents/MacOS/muxhaven-host"
agent["ProgramArguments"] = ["muxhaven-host", "--namespace", namespace]
with open(path, "wb") as destination:
    plistlib.dump(agent, destination, sort_keys=False)
PY
chmod 600 "$output/Contents/Info.plist" "$agent"
/usr/bin/plutil -lint "$output/Contents/Info.plist" "$agent" >/dev/null
# The immutable runtime must be private before signing and never mutated after.
test "$(stat -f %Lp "$output")" = 700 || fail 'a public Host runtime root'
for directory in "$output/Contents" "$output/Contents/MacOS" "$output/Contents/Helpers" \
    "$output/Contents/Resources" "$output/Contents/Library" "$output/Contents/Library/LaunchAgents"; do
    test "$(stat -f %Lp "$directory")" = 700 || fail "a public Host runtime directory: $directory"
done
test "$(stat -f %Lp "$output/Contents/Info.plist")" = 600 || fail 'public Host runtime Info.plist'
test "$(stat -f %Lp "$host_manifest")" = 600 || fail 'public Host runtime manifest'
test "$(stat -f %Lp "$agent")" = 600 || fail 'public Host runtime agent'
test "$(stat -f %Lp "$output/Contents/MacOS/muxhaven-host")" = 700 || fail 'non-private Host executable'
test "$(stat -f %Lp "$output/Contents/Helpers/muxhaven-hook")" = 700 || fail 'non-private hook executable'
test "$(stat -f %Lp "$output/Contents/Helpers/muxhaven-agent")" = 700 || fail 'non-private agent executable'
test "$(stat -f %Lp "$output/Contents/Resources/MuxHaven_MuxHavenIngress.bundle")" = 700 \
    || fail 'non-private Ingress resource bundle'
test "$(stat -f %Lp "$output/Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources/ClaudeAgentOrchestrationPrompt.md")" = 600 \
    || fail 'public agent orchestration prompt'
printf 'Assembled %s key=%s\n' "$output" "$key"
