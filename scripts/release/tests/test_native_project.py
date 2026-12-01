"""Check the checked-in native project against the app sources it must compile."""
from collections import Counter
import json
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[3]
PROJECT = ROOT / 'release/MuxHaven.xcodeproj/project.pbxproj'
IDENTIFIER = r'[A-F0-9]{24}'


def scalar(body, key, default=None):
    match = re.search(r'\b' + key + r' = ("(?:\\.|[^"\\])*"|[^;\n]+);', body)
    if match is None:
        return default
    value = match[1].strip()
    return json.loads(value) if value.startswith('"') else value


def references(body, key):
    match = re.search(r'\b' + key + r' = \((.*?)\);', body, re.DOTALL)
    if match is None:
        raise AssertionError(f'Missing {key} list in generated Xcode project')
    return re.findall(IDENTIFIER, match[1])


def section_objects(source, kind):
    section = source.split(f'/* Begin {kind} section */', 1)[1].split(f'/* End {kind} section */', 1)[0]
    return dict(re.findall(r'^\t\t(' + IDENTIFIER + r')[^\n]* = \{\n(.*?)^\t\t\};',
                           section, re.DOTALL | re.MULTILINE))


class NativeProjectSourceTests(unittest.TestCase):
    def test_each_native_target_compiles_all_and_only_its_current_swift_sources(self):
        # A removed, renamed, newly added, duplicated, or wrong-target source must
        # fail here before Tokyo reserves a version or starts a paid Cloud build.
        source = PROJECT.read_text()
        groups = section_objects(source, 'PBXGroup')
        phases = section_objects(source, 'PBXSourcesBuildPhase')
        targets = section_objects(source, 'PBXNativeTarget')
        files = dict(re.findall(r'^\t\t(' + IDENTIFIER + r')[^\n]* = \{isa = PBXFileReference; ([^\n]*)\};',
                                source, re.MULTILINE))
        builds = dict(re.findall(r'^\t\t(' + IDENTIFIER + r')[^\n]* = \{isa = PBXBuildFile; fileRef = ('
                                 + IDENTIFIER + r')\b', source, re.MULTILINE))
        parents = {}
        for group_id, group in groups.items():
            for child in references(group, 'children'):
                self.assertNotIn(child, parents, 'Ambiguous source group membership')
                parents[child] = group_id

        def source_path(identity, visited=frozenset()):
            self.assertNotIn(identity, visited, 'Cyclic source group membership')
            body = groups[identity] if identity in groups else files[identity]
            tree = scalar(body, 'sourceTree')
            self.assertIn(tree, ('<group>', 'SOURCE_ROOT'))
            parent = parents.get(identity)
            base = (source_path(parent, visited | {identity})
                    if tree == '<group>' and parent else PROJECT.parent.parent)
            return (base / scalar(body, 'path', '')).resolve()

        by_name = {scalar(body, 'name'): body for body in targets.values()}
        for target, directory in {'MuxHaven': 'Apps/MuxHavenMac',
                                  'muxhaven-host': 'Apps/MuxHavenHostService',
                                  'muxhaven-hook': 'Apps/MuxHavenHook',
                                  'muxhaven-agent': 'Apps/MuxHavenAgent'}.items():
            with self.subTest(target=target):
                source_phases = [phases[identity] for identity in references(by_name[target], 'buildPhases')
                                 if identity in phases]
                self.assertEqual(len(source_phases), 1)
                actual = [source_path(builds[identity]).relative_to(ROOT).as_posix()
                          for identity in references(source_phases[0], 'files')]
                expected = [path.relative_to(ROOT).as_posix() for path in (ROOT / directory).rglob('*.swift')]
                missing = sorted((Counter(expected) - Counter(actual)).elements())
                stale = sorted((Counter(actual) - Counter(expected)).elements())
                self.assertEqual(Counter(actual), Counter(expected),
                                 f'{target}: missing={missing}, stale={stale}. '
                                 'Regenerate with xcodegen generate --spec release/project.yml --project release')


class NativeProjectSupportPhaseTests(unittest.TestCase):
    def test_support_phase_runs_the_checkout_script_without_inlining_it(self):
        source = PROJECT.read_text()
        targets = section_objects(source, 'PBXNativeTarget')
        app, = (target for target in targets.values() if scalar(target, 'name') == 'MuxHaven')
        phases = section_objects(source, 'PBXShellScriptBuildPhase')
        support = [phases[identity] for identity in references(app, 'buildPhases') if identity in phases
                   and scalar(phases[identity], 'name') == 'Assemble Host support app and pinned observation helper']
        self.assertEqual(len(support), 1)
        self.assertEqual(scalar(support[0], 'shellScript').strip(),
                         'exec /bin/bash "${SRCROOT}/assemble-support-app.sh"')


if __name__ == '__main__':
    unittest.main()
