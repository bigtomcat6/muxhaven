#!/bin/bash
# Build a disposable XCUITest project for the packaged MuxHaven app.
#
# The repository intentionally does not carry a UI-test target. Xcode 27's
# xcodeproj command creates the minimal project in the guest's temporary space,
# so Package.swift and release/project.yml stay owned by the application work.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077

fixture=$(cd -P "$(dirname "$0")" && pwd -P)
destination=${1:?usage: make-ui-test-project.sh <empty directory>}
test -d "$destination" && test ! -L "$destination" || {
    printf 'Refusing an unsafe UI-test destination: %s\n' "$destination" >&2
    exit 2
}
test -z "$(find "$destination" -mindepth 1 -maxdepth 1 -print -quit)" || {
    printf 'Refusing a non-empty UI-test destination: %s\n' "$destination" >&2
    exit 2
}

xcodeproj=$(/usr/bin/xcrun --find xcodeproj 2>/dev/null || true)
test -n "$xcodeproj" && test -x "$xcodeproj" || {
    printf 'BLOCKED: Xcode does not provide the xcodeproj project writer.\n' >&2
    exit 77
}

cd "$destination"
mkdir -m 700 Sources
cp "$fixture/AgentOrchestrationGUITests.swift" Sources/AgentOrchestrationGUITests.swift

"$xcodeproj" init AgentOrchestrationGUITests.xcodeproj >/dev/null
"$xcodeproj" group add Sources >/dev/null
"$xcodeproj" target add AgentOrchestrationGUITests --product-type ui-test-bundle >/dev/null
"$xcodeproj" group add-file AgentOrchestrationGUITests.swift --group Sources >/dev/null
"$xcodeproj" target phase add --target AgentOrchestrationGUITests sources >/dev/null
"$xcodeproj" group include AgentOrchestrationGUITests.swift --group Sources \
    --target AgentOrchestrationGUITests --phase 1 >/dev/null

set_setting() {
    "$xcodeproj" setting set --target AgentOrchestrationGUITests "$1" "$2" >/dev/null
}
set_setting PRODUCT_BUNDLE_IDENTIFIER org.muxhaven.agent-orchestration-gui.tests
set_setting SWIFT_VERSION 6.0
set_setting MACOSX_DEPLOYMENT_TARGET 26.0
set_setting CODE_SIGN_IDENTITY -
set_setting CODE_SIGN_STYLE Manual
set_setting GENERATE_INFOPLIST_FILE YES
"$xcodeproj" setting set-multi --target AgentOrchestrationGUITests ARCHS arm64 >/dev/null
set_setting ONLY_ACTIVE_ARCH YES
set_setting ENABLE_HARDENED_RUNTIME NO
set_setting ALWAYS_SEARCH_USER_PATHS NO

target_id=$(/usr/bin/python3 - <<'PY'
import re
from pathlib import Path
text = Path('AgentOrchestrationGUITests.xcodeproj/project.xcproj').read_text(encoding='utf-8')
match = re.search(r'"name":\s*"AgentOrchestrationGUITests",\s*"id":\s*"([0-9A-F]+)"', text)
if not match:
    raise SystemExit('UI-test target identity was not found')
print(match.group(1))
PY
)

scheme_directory=AgentOrchestrationGUITests.xcodeproj/xcshareddata/xcschemes
mkdir -p "$scheme_directory"
cat > "$scheme_directory/AgentOrchestrationGUITests.xcscheme" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2720" version="1.7">
  <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
    <BuildActionEntries>
      <BuildActionEntry buildForTesting="YES" buildForRunning="NO" buildForProfiling="NO" buildForArchiving="NO" buildForAnalyzing="NO">
        <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="$target_id" BuildableName="AgentOrchestrationGUITests.xctest" BlueprintName="AgentOrchestrationGUITests" ReferencedContainer="container:AgentOrchestrationGUITests.xcodeproj"/>
      </BuildActionEntry>
    </BuildActionEntries>
  </BuildAction>
  <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES" shouldAutocreateTestPlan="YES">
    <Testables>
      <TestableReference skipped="NO" parallelizable="NO">
        <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="$target_id" BuildableName="AgentOrchestrationGUITests.xctest" BlueprintName="AgentOrchestrationGUITests" ReferencedContainer="container:AgentOrchestrationGUITests.xcodeproj"/>
      </TestableReference>
    </Testables>
  </TestAction>
</Scheme>
EOF

printf 'Prepared %s/AgentOrchestrationGUITests.xcodeproj\n' "$destination"
