"""Offline boundary tests; never execute an installed harness or read real HOME."""
import ast
import contextlib
import io
import json
import importlib.util
from pathlib import Path
import subprocess
import shutil
import tempfile
import types
import unittest
from unittest.mock import Mock, patch

PATH = Path(__file__).resolve().parents[1] / 'real-smoke.py'
SHARED_PATH = PATH.with_name('shared-services.py')
source = PATH.read_text()
# The original one-shot tool executes providers at import. Do not import it until guarded.
if any(isinstance(node, ast.If) and isinstance(node.test, ast.Compare)
       and isinstance(node.test.left, ast.Name) and node.test.left.id == '__name__'
       for node in ast.parse(source).body):
    spec = importlib.util.spec_from_file_location('real_smoke', PATH)
    smoke = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(smoke)
else:
    smoke = types.SimpleNamespace()
shared_spec = importlib.util.spec_from_file_location('real_smoke_shared', SHARED_PATH)
shared = importlib.util.module_from_spec(shared_spec)
shared_spec.loader.exec_module(shared)


class RealSmokeTests(unittest.TestCase):
    def test_canonical_frame_detection_uses_actual_wire_enum_shape(self):
        client = object.__new__(smoke.Client)
        client.presented = set()
        frame = json.dumps({'id':'A','body':{'update':{'_0':{'bytes':{'_0':'YWJj'}}}}}).encode()
        client.read = Mock(side_effect=[__import__('struct').pack('!I',len(frame)),frame])
        client.frame()
        self.assertEqual(client.presented, {'a'})

    def test_stable_v2_runtime_and_fixture_helpers_use_numeric_patch_policy(self):
        # Exact reviewed binaries stay available to the shared-service helper; the
        # native-tabs admission below covers every stable 2.2/2.3/2.4 patch.
        self.assertEqual(smoke.V2_VERSIONS,
                         ('2.1.4', '2.2.0', '2.2.5', '2.2.7', '2.3.0', '2.3.2', '2.4.0', '2.4.2'))
        for version in ('2.2.5', '2.2.7', '2.3.2', '2.4.0', '2.4.2'):
            self.assertTrue(smoke.is_native_tabs_version(version), version)
            self.assertTrue(smoke.is_v2_version(version), version)
            self.assertTrue(smoke.is_supported_version(version), version)
        self.assertIn('2.2.5', smoke.VERSIONS)
        for version in ('2.1.4', '1.19.4'):
            self.assertFalse(smoke.is_native_tabs_version(version), version)
        for version in ('2.1.5', '2.5.0', '2.4.0-rc.1', '2.4.0+build.7', 'v2.4.2', '2.4'):
            self.assertFalse(smoke.is_v2_version(version), version)
            self.assertFalse(smoke.is_supported_version(version), version)
        self.assertEqual(smoke.seed_contract('2.4.2'), ('/api/info', '/api/session'))
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            (base / 'home').mkdir(mode=0o700)
            (base / 'project').mkdir(mode=0o700)
            env = smoke.sanitized_environment(base, Path('/private/opencode'))
            # The helper renders a 2.4.2 synthetic driver that gates native mode and
            # accepts only exact base mode; it does not assert private OpenTUI geometry.
            source = smoke.prepare_synthetic_driver(base, '2.4.2', first_turn=False)
            self.assertIn('OPENCODE_CLI_CONFIG_CONTENT', source)
            config = smoke.fixture_configuration('2.4.2', 9401)
            self.assertIn('muxhaven-fixture', config['providers'])
            tabs = smoke.prepare_native_tabs_driver(base, ['ses_a'])
            self.assertIn('OPENCODE_CLI_CONFIG_CONTENT', tabs)
            driver = (base / 'native-tabs-driver' / 'tui.js').read_text()
            self.assertIn('^'+smoke.NATIVE_TABS_VERSION.pattern+'$', driver)
            self.assertIn('api.ui.tabs.open', driver)
            self.assertIn('api.ui.tabs.focus', driver)
            self.assertNotIn('tabs.select', driver)

    def test_native_tabs_require_version_specific_launch_and_native_revisions(self):
        # The Host advertises 3 for 2.2.0, 4 for other 2.2.x, 5 for 2.3.x and 6 for
        # 2.4.x; a native run must also negotiate both tab revisions at 1.
        for version, revision in (('2.2.0', 3), ('2.2.5', 4), ('2.2.7', 4), ('2.3.0', 5),
                                  ('2.3.2', 5), ('2.4.0', 6), ('2.4.2', 6), ('2.1.4', 2),
                                  ('1.19.4', 2)):
            self.assertEqual(smoke.required_launch_revision(version), revision, version)
        hello = {'openCodeLaunchRevision': 6, 'openCodeTabAttentionRevision': 1,
                 'openCodeNativeTabsRevision': 1}
        smoke.validate_host_capabilities(hello, '2.4.2', native_tabs=True)
        for key in ('openCodeTabAttentionRevision', 'openCodeNativeTabsRevision'):
            missing = dict(hello); missing[key] = 0
            with self.assertRaisesRegex(RuntimeError, 'native tab revisions 1'):
                smoke.validate_host_capabilities(missing, '2.4.2', native_tabs=True)
        with self.assertRaisesRegex(RuntimeError, 'version-aware'):
            smoke.validate_host_capabilities(dict(hello, openCodeLaunchRevision=5), '2.4.2', native_tabs=True)
        smoke.validate_host_capabilities({'openCodeLaunchRevision': 2}, '2.1.4', native_tabs=False)
        with self.assertRaisesRegex(RuntimeError, 'version-aware'):
            smoke.validate_host_capabilities({'openCodeLaunchRevision': 1}, '2.1.4', native_tabs=False)
        source = Path(smoke.__file__).read_text()
        self.assertIn('validate_host_capabilities(client.hello, args.expect_version, native_tabs=native_tabs)', source)
        self.assertIn("native_tabs and not is_native_tabs_version(args.expect_version)", source)

        ssh = shared
        self.assertIn("version in ('2.2.0', '2.2.5')", Path(shared.__file__).read_text())
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            for version in ('2.1.4', '2.2.0', '2.2.5', '2.2.7', '2.3.2', '2.4.2'):
                shared.validate_version(version)
            with self.assertRaises(ValueError):
                # The shared-service helper keeps its reviewed exact list; the
                # numeric patch policy above belongs to native-window-tabs runs.
                shared.validate_version('2.2.6')
            shared.write_configurations(base, '2.4.2', (12345, 12346))
            row = {'activity': {'status': {'monitoring': 'live', 'evidence': {'source': 'openCodeTUI'},
                                           'boundSession': {'rawValue': 'ses_1'}}},
                   'openCodeNativeTabs': {'snapshot': {'complete': True}},
                   'openCodeAttention': {'complete': True}}
            self.assertTrue(shared.binding_ready(row, 'ses_1', native_tabs=True))
            self.assertFalse(shared.binding_ready({}, 'ses_1', native_tabs=True))

    def test_native_window_tabs_rejects_unstable_or_non_native_versions_before_any_probe(self):
        for requested in ('2.1.4', '2.5.0', '2.4.0-rc.1', '2.4.0+build.7', '2.4'):
            with self.subTest(requested=requested), tempfile.TemporaryDirectory() as tmp:
                base = Path(tmp)
                args = types.SimpleNamespace(host=Path('/candidate/host'), opencode=Path('/candidate/opencode'),
                                             expect_version=requested, scenario='native-window-tabs')
                with patch.object(smoke.tempfile, 'mkdtemp', return_value=str(base)), \
                     patch.object(smoke, 'verify_runtime') as version, \
                     patch.object(smoke.subprocess, 'Popen') as launch, contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(smoke.run(args), 1)
                version.assert_not_called()
                launch.assert_not_called()
                self.assertIn('2.2.x', json.loads((base/'result.json').read_text())['error'])

    def test_native_window_driver_stops_at_modal_without_mutation(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            smoke.prepare_native_tabs_driver(base, ['ses-a', 'ses-b', 'ses-c'])
            driver = base/'native-tabs-driver/tui.js'
            program = f'''import assert from "node:assert/strict";
import {{readFileSync}} from "node:fs";
const mutate=()=>{{throw new Error("Must not answer or bypass a modal");}};
const api={{app:{{version:"2.2.0"}},keymap:{{mode:{{current:()=>"modal"}},dispatch:mutate}},
ui:{{tabs:{{open:mutate,focus:mutate}}}},client:{{session:{{prompt:mutate}}}}}};
const dispose=(await import({json.dumps(driver.as_uri())})).default.setup(api);
await new Promise(resolve=>setTimeout(resolve,120));
assert.equal(JSON.parse(readFileSync({json.dumps(str(base/'native-tabs-result.json'))},"utf8")).blocked,"native-input-gate");
dispose();'''
            result = subprocess.run([shutil.which('node'), '--input-type=module', '-e', program],
                capture_output=True, text=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(driver.stat().st_mode & 0o777, 0o600)
            self.assertEqual(driver.parent.stat().st_mode & 0o777, 0o700)
            self.assertNotIn('.prompt(', driver.read_text())
            self.assertNotIn('.reply(', driver.read_text())

    def test_native_window_cli_accepts_stable_patch_versions(self):
        for version in ('2.2.0', '2.2.5', '2.2.7', '2.3.0', '2.3.2', '2.4.0', '2.4.2'):
            args = smoke.arguments(['--host','/candidate/host','--opencode','/candidate/opencode',
                                    '--expect-version',version,'--scenario','native-window-tabs'])
            self.assertEqual(args.scenario, 'native-window-tabs')
        for version in ('2.5.0', '2.4.0-rc.1', '2.4.0+build.7', '2.4'):
            with self.assertRaises(SystemExit):
                smoke.arguments(['--host','/candidate/host','--opencode','/candidate/opencode',
                                 '--expect-version',version,'--scenario','native-window-tabs'])
        # 2.1.4 remains a supported non-native v2 transport; the native scenario
        # refuses it at run admission rather than during ordinary CLI parsing.
        self.assertEqual(smoke.arguments(['--host','/candidate/host','--opencode','/candidate/opencode',
                                          '--expect-version','2.1.4','--scenario','selection']).expect_version, '2.1.4')

    def test_native_driver_waits_for_host_gate_and_cancels_delayed_witness_on_dispose(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp); smoke.prepare_native_tabs_driver(base, ['ses-a','ses-b','ses-c'])
            program = f'''import assert from "node:assert/strict";
import {{writeFileSync,existsSync}} from "node:fs";
const calls=[], pause=ms=>new Promise(resolve=>setTimeout(resolve,ms));
const api={{app:{{version:"2.2.0"}},keymap:{{mode:{{current:()=>"base"}}}},
data:{{session:{{sync:async id=>calls.push(["sync",id])}}}},
ui:{{tabs:{{open:id=>{{calls.push(["open",id]);return true;}},focus:id=>{{calls.push(["focus",id]);return true;}}}}}},
get renderer(){{throw new Error("Disposed probe must not touch the renderer");}}}};
const dispose=(await import({json.dumps((base/'native-tabs-driver/tui.js').as_uri())})).default.setup(api);
await pause(100);assert.deepEqual(calls,[]);
writeFileSync({json.dumps(str(base/'native-tabs-start.json'))},'{{"ready":true}}',{{mode:0o600}});
await pause(150);assert.equal(calls.length,7);assert.deepEqual(calls.at(-1),["focus","ses-a"]);
dispose();await pause(600);
assert.equal(existsSync({json.dumps(str(base/'native-layout.json'))}),false);'''
            result = subprocess.run([shutil.which('node'),'--input-type=module','-e',program],
                capture_output=True,text=True,timeout=5)
            self.assertEqual(result.returncode,0,result.stderr)

    def test_native_driver_uses_numeric_full_match_for_stable_patches(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp); smoke.prepare_native_tabs_driver(base, ['ses-a','ses-b'])
            driver = (base/'native-tabs-driver/tui.js').as_uri()
            start = base/'native-tabs-start.json'; witness = base/'native-tabs-result.json'
            program = f'''import assert from "node:assert/strict";
import {{writeFileSync,readFileSync,rmSync}} from "node:fs";
const pause=ms=>new Promise(resolve=>setTimeout(resolve,ms));
const accepted=["2.2.0","2.2.5","2.2.7","2.3.2","2.4.2"];
const rejected=["2.1.4","2.5.0","2.4.0-rc.1","2.4.0+build.7","2.4"];
const run=async version=>{{
  rmSync({json.dumps(str(start))},{{force:true}}); rmSync({json.dumps(str(witness))},{{force:true}});
  const calls=[];
  const api={{app:{{version}},keymap:{{mode:{{current:()=>"base"}}}},
    data:{{session:{{sync:async id=>calls.push(["sync",id])}}}},
    ui:{{tabs:{{open:id=>{{calls.push(["open",id]);return true;}},focus:id=>{{calls.push(["focus",id]);return true;}}}}}},
    get renderer(){{throw new Error("Disposed probe must not touch the renderer");}}}};
  const dispose=(await import({json.dumps(driver)})).default.setup(api);
  await pause(80); const before=calls.length;
  writeFileSync({json.dumps(str(start))},'{{"ready":true}}',{{mode:0o600}});
  await pause(140); const after=calls.length; dispose(); await pause(20);
  let blocked=null;
  try {{ blocked=JSON.parse(readFileSync({json.dumps(str(witness))},"utf8")).blocked; }} catch {{}}
  return [before,after,blocked];
}};
for(const version of accepted){{
  assert.deepEqual(await run(version),[0,5,null],version);
}}
for(const version of rejected){{
  assert.deepEqual(await run(version),[0,0,"native-input-gate"],version);
}}
'''
            node = shutil.which('node'); self.assertIsNotNone(node)
            result = subprocess.run([node,'--input-type=module','-e',program],
                capture_output=True,text=True,timeout=6)
            self.assertEqual(result.returncode,0,result.stderr)

    def test_import_is_inert_and_environment_has_no_inherited_credentials(self):
        self.assertTrue(hasattr(smoke, 'sanitized_environment'))
        env = smoke.sanitized_environment(Path('/private/tmp/fixture'), Path('/explicit/native'))
        self.assertEqual(env['HOME'], '/private/tmp/fixture/home')
        self.assertEqual(env['PATH'], '/explicit:/usr/bin:/bin:/usr/sbin:/sbin')
        self.assertNotIn('OPENAI_API_KEY', env)
        self.assertNotIn('OPENCODE_CONFIG_CONTENT', env)
        self.assertNotIn('OPENCODE_SERVER_PASSWORD', env)

    def test_refuses_unexpected_runtime_before_host_start(self):
        self.assertTrue(hasattr(smoke, 'verify_runtime'))
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            binary = root / "native '雪'"
            binary.write_text('synthetic executable bytes')
            binary.chmod(0o700)
            calls = []
            def run(args, **kwargs):
                calls.append((args, kwargs))
                return subprocess.CompletedProcess(args, 0, stdout='2.1.5\n', stderr='')
            with self.assertRaises(ValueError):
                smoke.verify_runtime(binary, '2.1.4', {}, root, run=run)
            self.assertEqual(calls[0][0], [str(binary.resolve()), '--version'])
            self.assertEqual(calls[0][1]['stdin'], subprocess.DEVNULL)
            self.assertEqual(calls[0][1]['timeout'], 2)
            self.assertFalse(calls[0][1].get('shell', False))

    def test_stable_patch_runtime_probe_uses_the_exact_version(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            binary = root/'opencode'; binary.write_text('synthetic executable bytes'); binary.chmod(0o700)
            def run(args, **kwargs):
                return subprocess.CompletedProcess(args, 0, stdout='opencode v2.4.2\n', stderr='')
            self.assertEqual(smoke.verify_runtime(binary, '2.4.2', {}, root, run=run), binary.resolve())
            for version in ('2.4.0-rc.1', '2.4.0+build.7', '2.5.0'):
                with self.assertRaises(ValueError):
                    smoke.verify_runtime(binary, version, {}, root, run=run)

    def test_exact_runtime_profiles_seed_api_and_loopback_only(self):
        self.assertTrue(hasattr(smoke, 'seed_contract'))
        self.assertEqual(smoke.seed_contract('2.1.4'), ('/api/info', '/api/session'))
        self.assertEqual(smoke.seed_contract('2.2.0'), ('/api/info', '/api/session'))
        self.assertEqual(smoke.seed_contract('2.4.2'), ('/api/info', '/api/session'))
        self.assertEqual(smoke.seed_contract('1.19.4'), ('/global/health', '/session'))
        with self.assertRaises(ValueError): smoke.seed_contract('2.1.5')
        with self.assertRaises(ValueError): smoke.seed_contract('2.4.0-rc.1')
        with self.assertRaises(ValueError): smoke.seed_contract('2.5.0')
        with self.assertRaises(ValueError): smoke.loopback_request(1234, '//foreign/host')
        with self.assertRaises(ValueError): smoke.loopback_request(1234, 'https://example.invalid')

    def test_private_gate_is_published_only_after_complete_write(self):
        with tempfile.TemporaryDirectory() as tmp:
            target=Path(tmp)/'gate.json'
            original=smoke.os.fdopen
            test=self
            def delayed(fd,mode):
                stream=original(fd,mode)
                class Writer:
                    def __enter__(self): return self
                    def __exit__(self,*args): return stream.__exit__(*args)
                    def write(self,data):
                        stream.write(data[:1]); stream.flush()
                        test.assertFalse(target.exists(), 'A TUI must never observe a partial gate')
                        stream.write(data[1:])
                return Writer()
            with patch.object(smoke.os,'fdopen',side_effect=delayed):
                smoke.private_write(target,b'{"newConversation":true}')
            self.assertEqual(json.loads(target.read_text()),{'newConversation':True})
            with self.assertRaises(FileExistsError): smoke.private_write(target,b'overwrite')
            self.assertEqual(json.loads(target.read_text()),{'newConversation':True})

    def test_shared_scenarios_keep_explicit_binary_contract(self):
        for scenario in ('shared-services','configuration-isolation'):
            args=smoke.arguments(['--host','/candidate/host','--opencode','/candidate/opencode',
                                 '--expect-version','2.2.0','--scenario',scenario])
            self.assertEqual(args.scenario,scenario)

    def test_cli_requires_explicit_binaries_and_version(self):
        self.assertTrue(hasattr(smoke, 'arguments'))
        with self.assertRaises(SystemExit): smoke.arguments([])
        args = smoke.arguments(['--host', '/candidate/host', '--opencode', '/candidate/opencode', '--expect-version', '2.1.4'])
        self.assertEqual(args.scenario, 'selection')
        with self.assertRaises(SystemExit):
            smoke.arguments(['--host', '/candidate/host', '--opencode', 'opencode', '--expect-version', '2.1.4'])

    def test_first_turn_scenario_uses_a_fresh_native_conversation(self):
        args = smoke.arguments(['--host', '/candidate/host', '--opencode', '/candidate/opencode',
                                '--expect-version', '2.1.4', '--scenario', 'first-turn'])
        self.assertEqual(args.scenario, 'first-turn')
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            with self.assertRaises(ValueError): smoke.prepare_synthetic_driver(base, '1.19.4', first_turn=True)
            smoke.prepare_synthetic_driver(base, '2.1.4', first_turn=True)
            driver = base/'synthetic-driver/tui.js'
            gate = base/'prompt-gates/00000000-0000-0000-0000-000000000001.json'
            program = f'''import assert from "node:assert/strict";
import {{writeFileSync,readFileSync}} from "node:fs";
const pause=ms=>new Promise(resolve=>setTimeout(resolve,ms)); const calls=[];
let route={{type:"home"}};
const api={{location:{{directory:"/fixture"}},ui:{{router:{{current:()=>route,navigate:value=>{{calls.push("navigate");route=value;}}}}}},
client:{{session:{{create:async input=>{{assert.deepEqual(input.location,{{directory:"/fixture"}});assert.equal(input.title,undefined,"Keep native automatic title generation enabled");calls.push("create");return {{id:"ses-new"}};}},
prompt:async input=>{{assert.deepEqual(input,{{sessionID:"ses-new",text:"Reply with OK"}});assert.equal(route.sessionID,"ses-new");calls.push("prompt");}}}}}}}};
const plugin=(await import({json.dumps(driver.as_uri())})).default;
const dispose=plugin.setup(api);
await pause(80); assert.deepEqual(calls,[],"No admission before the disposable Host's home gate");
writeFileSync({json.dumps(str(gate))},JSON.stringify({{newConversation:true}}),{{mode:0o600}});
await pause(180); assert.deepEqual(calls,["create","navigate","prompt"]);
assert.equal(JSON.parse(readFileSync({json.dumps(str(gate)+'.result')},"utf8")).blocked,null);
dispose();'''
            result = subprocess.run([shutil.which('node'), '--input-type=module', '-e', program],
                capture_output=True, text=True, timeout=5,
                env={'MUXHAVEN_TERMINAL_ID':'00000000-0000-0000-0000-000000000001'})
            self.assertEqual(result.returncode,0,result.stderr)

    def test_first_turn_observer_does_not_erase_a_transient_loss(self):
        client = Mock()
        client.row.side_effect = [
            {'activity':{'status':{'monitoring':'lost'}}},
            {'activity':{'status':{'monitoring':'live','lastTurnResult':{'status':'completed'}}}},
        ]
        with self.assertRaisesRegex(RuntimeError, 'lost monitoring'):
            smoke.wait_for_first_turn(client, {'rawValue':'fixture'})
        self.assertEqual(client.row.call_count,1)
        client.row.side_effect = [
            {'activity':{'status':{'monitoring':'live','agent':'working'}}},
            {'activity':{'status':{'monitoring':'live','lastTurnResult':{'status':'completed'}}}},
        ]
        self.assertTrue(smoke.wait_for_first_turn(client, {'rawValue':'fixture'}))

    def test_runtime_mismatch_never_starts_a_host_and_retains_private_result(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            args = types.SimpleNamespace(host=Path('/candidate/host'), opencode=Path('/candidate/opencode'),
                                         expect_version='2.1.4', scenario='selection')
            with patch.object(smoke.tempfile, 'mkdtemp', return_value=str(base)), \
                 patch.object(smoke, 'verify_runtime', side_effect=ValueError('mismatch')), \
                 patch.object(smoke.subprocess, 'Popen') as launch, contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(smoke.run(args), 1)
            launch.assert_not_called()
            self.assertEqual((base/'result.json').stat().st_mode & 0o777, 0o600)

    def test_owned_timeout_cleanup_never_uses_a_saved_pid(self):
        child = Mock(pid=32123)
        child.poll.return_value = None
        child.wait.side_effect = [subprocess.TimeoutExpired('owned fixture', 5), 0]
        with patch.object(smoke.os, 'killpg') as kill:
            smoke.stop(child)
        self.assertEqual([call.args[0] for call in kill.call_args_list], [child.pid, child.pid])
        self.assertEqual(child.wait.call_count, 2)

    def test_disposable_home_prepares_native_application_support(self):
        self.assertTrue(hasattr(smoke, 'prepare_workspace'))
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            smoke.prepare_workspace(base)
            self.assertTrue((base/'home/Library/Application Support').is_dir())
            self.assertEqual((base/'tmp').stat().st_mode & 0o777, 0o700)

    def test_artifact_lookup_is_scoped_to_owned_terminal_ids(self):
        self.assertTrue(hasattr(smoke, 'find_artifacts'))
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp); owned = {'rawValue':'00000000-0000-0000-0000-000000000001'}
            directory = root/'MuxHaven-fixture'/owned['rawValue']; directory.mkdir(parents=True)
            file = directory/'opencode-tui-fixture.mjs'; file.write_text('fixture'); file.chmod(0o600)
            foreign = root/'MuxHaven-fixture'/'other-terminal'; foreign.mkdir(); (foreign/'opencode-tui-private').write_text('unread')
            self.assertEqual(smoke.find_artifacts([root, root], [owned]), [file])

    def test_custom_runtime_base_artifacts_keep_private_shape(self):
        self.assertTrue(hasattr(smoke, 'private_artifacts_valid'))
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp); owned = {'rawValue':'00000000-0000-0000-0000-000000000002'}
            artifact = base/'MuxHaven-fixture'/owned['rawValue']/'opencode-tui-fixture'
            artifact.mkdir(parents=True); artifact.chmod(0o700)
            overlay = artifact/'tui.js'; overlay.write_text('fixture'); overlay.chmod(0o600)
            self.assertEqual(smoke.find_artifacts([base], [owned]), [artifact])
            self.assertTrue(smoke.private_artifacts_valid([artifact], [owned], '2.2.0'))
            self.assertTrue(smoke.private_artifacts_valid([artifact], [owned], '2.4.2'))
            extra = artifact/'unexpected'; extra.write_text('fixture'); extra.chmod(0o600)
            self.assertFalse(smoke.private_artifacts_valid([artifact], [owned], '2.2.0'))
            extra.unlink(); artifact.chmod(0o755)
            self.assertFalse(smoke.private_artifacts_valid([artifact], [owned], '2.2.0'))
            artifact.chmod(0o700); overlay.chmod(0o644)
            self.assertFalse(smoke.private_artifacts_valid([artifact], [owned], '2.2.0'))
            first = artifact/'opencode-tui-a.js'; first.write_text('fixture'); first.chmod(0o600)
            second = artifact/'opencode-tui-b.js'; second.write_text('fixture'); second.chmod(0o600)
            self.assertTrue(smoke.private_artifacts_valid([first, second], [owned], '1.19.4'))
            second.chmod(0o644)
            self.assertFalse(smoke.private_artifacts_valid([first, second], [owned], '1.19.4'))

    def test_synthetic_prompt_waits_for_native_binding_without_permission_keystrokes(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)/'run'; base.mkdir()
            binary = Path(tmp)/'native'; binary.write_bytes(b'fixture'); binary.chmod(0o700)
            artifacts = []
            for n in range(4):
                artifact = Path(tmp)/str(n); artifact.write_text('fixture'); artifact.chmod(0o600); artifacts.append(artifact)
            calls, specifications, live = [], [], {}
            class Client:
                def __init__(self, path):
                    self.hello = {'openCodeLaunchRevision':2,'buildIdentity':{'statusRevision':3}}
                    self.socket = Mock()
                def call(self, operation, arguments=None):
                    calls.append(operation)
                    if operation == 'create':
                        spec = arguments['_0']; specifications.append(spec)
                        if spec['startup'].get('firstPrompt') and spec['startup'].get('resumeSessionID'): raise ValueError('Production startup rejects resume plus firstPrompt')
                        identity = {'rawValue':str(__import__('uuid').uuid4())}; live[identity['rawValue']] = spec
                        if len(specifications) == 1: live['failed-create-orphan'] = spec
                        return {'session':{'_0':{'id':identity}}}
                    if operation == 'attach': return {'attachment':{'_0':'fixture-attachment'}}
                    if operation == 'input': raise AssertionError('Must never type into a possible permission overlay')
                    if operation == 'forget': live.pop(arguments['_0']['rawValue'])
                    if operation == 'list': return {'sessions':{'_0':[{'id':{'rawValue':key}} for key in live]}}
                    return {}
                def row(self, terminal):
                    startup = live[terminal['rawValue']]['startup']
                    status = {'monitoring':'live','agent':'idle','evidence':{'source':'openCodeTUI'},
                              'boundSession':startup.get('resumeSessionID', {'rawValue':'ses-new-'+terminal['rawValue']})}
                    gate = base/'prompt-gates'/(terminal['rawValue'].upper()+'.json')
                    if gate.exists(): status['lastTurnResult'] = {'status':'completed'}
                    return {'activity':{'status':status}}
            def http(port, path, body=None, password=None):
                return {'id':'ses-'+body['title'][-1].lower()} if body else {'healthy':True}
            process = Mock(); process.poll.return_value = 0
            server = Mock(); server.server_address = ('127.0.0.1',1234)
            args = types.SimpleNamespace(host=binary,opencode=binary,expect_version='1.19.4',scenario='synthetic-turns')
            with patch.object(smoke.tempfile,'mkdtemp',return_value=str(base)), \
                 patch.object(smoke,'verify_runtime',return_value=binary), \
                 patch.object(smoke.subprocess,'Popen',return_value=process), \
                 patch.object(smoke,'Client',Client), patch.object(smoke,'loopback_request',side_effect=http), \
                 patch.object(smoke,'until',side_effect=lambda operation, timeout=30: (operation() or (_ for _ in ()).throw(TimeoutError('completion before binding'))) if operation.__name__ == 'completed' else operation()), \
                 patch.object(smoke,'find_artifacts',return_value=artifacts), \
                 patch.object(smoke.http.server,'ThreadingHTTPServer',return_value=server), \
                 patch.object(smoke.threading,'Thread'), patch.object(smoke.FixtureModel,'requests',1), \
                 contextlib.redirect_stdout(io.StringIO()):
                result = smoke.run(args)
            self.assertFalse(live, 'Cleanup must include failed-create rows in the owned namespace')
            self.assertNotIn('input',calls)
            self.assertEqual(result,0, (base/'result.json').read_text())
            self.assertTrue(all(not spec['startup'].get('firstPrompt') for spec in specifications))
            self.assertTrue(all(spec['startup'].get('resumeSessionID') for spec in specifications))
            driver = (base/'synthetic-driver/tui.mjs').read_text()
            self.assertIn('api.client.session.prompt', driver)
            self.assertIn('native-dialog-open', driver)

    def test_failure_summary_never_copies_message_or_tool_payloads(self):
        row = {'activity': {'status': {'agent': 'idle', 'monitoring': 'live',
            'boundSession': {'rawValue':'ses-fixture'}, 'messages':['private fixture text'],
            'evidence': {'ignoredReason':'awaitingPrompt', 'payload':'private arguments'}}}}
        result = smoke.status_summary(row)
        self.assertEqual(result['ignored_reason'], 'awaitingPrompt')
        self.assertNotIn('private', str(result))
        self.assertNotIn('ses-fixture', str(result))

    def test_native_sdk_driver_waits_for_gate_and_refuses_open_dialog(self):
        for version, blocked in [('1.19.4',False),('2.1.4',False),('2.2.0',False),('2.4.2',False),
                                 ('1.19.4',True),('2.2.0',True),('2.4.2',True)]:
            with self.subTest(version=version, blocked=blocked), tempfile.TemporaryDirectory() as tmp:
                base = Path(tmp); smoke.prepare_synthetic_driver(base, version)
                v2 = smoke.is_v2_version(version)
                driver = base/'synthetic-driver'/('tui.js' if v2 else 'tui.mjs')
                gate = base/'prompt-gates/00000000-0000-0000-0000-000000000001.json'
                expected = {'sessionID':'ses-root','text':'Reply with OK'} if v2 else {'sessionID':'ses-root','parts':[{'type':'text','text':'Reply with OK'}]}
                program = f'''import assert from "node:assert/strict";
import {{writeFileSync,readFileSync}} from "node:fs";
const pause=ms=>new Promise(resolve=>setTimeout(resolve,ms)); let calls=0;
const api={{keymap:{{mode:{{current:()=>{json.dumps('modal' if blocked else 'base')}}}}},route:{{current:{{params:{{sessionID:"ses-root"}}}}}},ui:{{router:{{current:()=>({{sessionID:"ses-root"}})}},dialog:{{open:{str(blocked).lower()}}}}},
client:{{session:{{prompt:async input=>{{assert.deepEqual(input,{json.dumps(expected)});calls++;}}}}}},lifecycle:{{onDispose:()=>{{}}}}}};
const plugin=(await import({json.dumps(driver.as_uri())})).default;
const dispose=plugin[{json.dumps('setup' if v2 else 'tui')}](api);
await pause(80); assert.equal(calls,0,"No request before Host binding gate");
writeFileSync({json.dumps(str(gate))},JSON.stringify({{sessionID:"ses-root"}}),{{mode:0o600}});
await pause(180); assert.equal(calls,{0 if blocked else 1});
assert.equal(JSON.parse(readFileSync({json.dumps(str(gate)+'.result')},"utf8")).blocked,{json.dumps('native-dialog-open' if blocked else None)});
dispose();'''
                node = shutil.which('node'); self.assertIsNotNone(node)
                result = subprocess.run([node,'--input-type=module','-e',program], capture_output=True, text=True,
                    env={'MUXHAVEN_TERMINAL_ID':'00000000-0000-0000-0000-000000000001'}, timeout=5)
                self.assertEqual(result.returncode,0,result.stderr)

    def test_fixture_configuration_cannot_address_a_remote_provider(self):
        self.assertTrue(hasattr(smoke, 'fixture_configuration'))
        for version in ['1.19.3', '1.19.4', '2.1.4', '2.2.0', '2.3.2', '2.4.2']:
            config = smoke.fixture_configuration(version, 1234)
            self.assertIn('http://127.0.0.1:1234/v1', str(config))
            self.assertNotIn('https://', str(config))
        with self.assertRaises(ValueError): smoke.fixture_configuration('2.1.5', 1234)
        with self.assertRaises(ValueError): smoke.fixture_configuration('2.4.0-rc.1', 1234)


if __name__ == '__main__':
    unittest.main()
