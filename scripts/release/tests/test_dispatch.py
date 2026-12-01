"""The nonpublishing Build preflight is an explicit, fixed-SHA opt-in."""
import importlib.util
from pathlib import Path
import sys
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'dispatch.py'
sys.path.insert(0, str(SCRIPT.parent))
spec = importlib.util.spec_from_file_location('dispatch', SCRIPT)
d = importlib.util.module_from_spec(spec)
spec.loader.exec_module(d)

SHA = 'a' * 40
OTHER_SHA = 'b' * 40
BUILD = '22222222-2222-4222-8222-222222222222'


class DispatchTests(unittest.TestCase):
    def preflight(self, **inputs):
        values = dict(preflight_only='true', expected_source_sha=SHA, github_sha=SHA,
                      checked_out_sha=SHA)
        values.update(inputs)
        return d.validate('build-preflight', **values)

    def test_matching_fixed_source_is_accepted(self):
        self.preflight()
        self.preflight(preflight_check_id='9', recover_preflight_build_id=BUILD)

    def test_sha_must_match_dispatch(self):
        for expected in ('', OTHER_SHA, 'a' * 39, 'A' * 40):
            with self.subTest(expected=expected), self.assertRaises(d.r.Failure):
                self.preflight(expected_source_sha=expected)
        with self.assertRaises(d.r.Failure):
            self.preflight(checked_out_sha=OTHER_SHA)

    def test_distribution_resume_recovery_and_retry_are_rejected(self):
        for name, value in (('resume_tag', 'v0.1.0'), ('recover_build_id', BUILD),
                            ('retry_failed_build', 'true')):
            with self.subTest(name=name), self.assertRaises(d.r.Failure):
                self.preflight(**{name: value})

    def test_preflight_recovery_requires_its_original_check(self):
        with self.assertRaises(d.r.Failure):
            self.preflight(recover_preflight_build_id=BUILD)
        for check_id in ('0', '-1', 'abc'):
            with self.subTest(check_id=check_id), self.assertRaises(d.r.Failure):
                self.preflight(preflight_check_id=check_id)
        with self.assertRaises(d.r.Failure):
            self.preflight(preflight_check_id='9', recover_preflight_build_id='wrong')

    def test_boolean_and_mode_must_be_explicit(self):
        for value in ('', 'TRUE', 'yes'):
            with self.subTest(value=value), self.assertRaises(d.r.Failure):
                self.preflight(preflight_only=value)
        with self.assertRaises(d.r.Failure):
            self.preflight(preflight_only='false')
        with self.assertRaises(d.r.Failure):
            d.validate('release', preflight_only='true', expected_source_sha='', github_sha=SHA,
                       checked_out_sha=SHA)
        d.validate('release', preflight_only='false', expected_source_sha='', github_sha=SHA,
                   checked_out_sha=SHA)

    def test_standard_release_rejects_a_preflight_pin(self):
        with self.assertRaises(d.r.Failure):
            d.validate('release', preflight_only='false', expected_source_sha=SHA,
                       github_sha=SHA, checked_out_sha=SHA)


if __name__ == '__main__':
    unittest.main()
