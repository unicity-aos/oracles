#!/usr/bin/env python3
"""Reject misleading restart and teardown results from the qualification harness."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
SOURCE = (ROOT / "scripts/qualify-installed-release.sh").read_text()
HELPERS = SOURCE[SOURCE.index("journey_passed=0"):SOURCE.index("# The caller")]


class QualificationLifecycle(unittest.TestCase):
    def run_probe(self, state: str, stop_status: int, passed: bool, optimized=False, cleanup_failure=False):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "bin"
            binary.mkdir()
            aos = binary / "aos"
            aos.write_text(
                "#!/bin/sh\n"
                'if [ "$1" = status ]; then printf \'{"state":"'
                + state + '"}\\n\'; exit 0; fi\n'
                f"exit {stop_status}\n"
            )
            aos.chmod(0o700)
            home = root / "home"
            home.mkdir()
            evidence = root / "evidence"
            evidence.mkdir()
            script = (
                f'set -euo pipefail\nrepo_root="{ROOT}"\nchecker="{ROOT}/scripts/check_installed_qualification.py"\n'
                f'evidence="{evidence}"\nwork="{home}"\nAOS_BIN_DIR="{binary}"\n'
                + ('rm() { return 1; }\n' if cleanup_failure else '')
                + HELPERS + f"\njourney_passed={int(passed)}\n"
            )
            result = subprocess.run(["bash", "-c", script], capture_output=True, text=True,
                                    env={**os.environ, "PYTHONOPTIMIZE": "1" if optimized else ""})
            return result.returncode, (evidence / "result.txt").read_text(), home.exists()

    def test_teardown_failure_cannot_leave_pass(self):
        for state, code in (("running", 0), ("stopped", 1)):
            with self.subTest(state=state, code=code):
                status, text, retained = self.run_probe(state, code, True)
                self.assertNotEqual(status, 0)
                self.assertTrue(text.startswith("FAIL:"), text)
                self.assertTrue(retained)

    def test_pass_requires_observed_stopped_teardown(self):
        status, text, retained = self.run_probe("stopped", 0, True)
        self.assertEqual(status, 0)
        self.assertTrue(text.startswith("PASS:"), text)
        self.assertFalse(retained)

    def test_incomplete_journey_fails_after_successful_teardown(self):
        status, text, retained = self.run_probe("stopped", 0, False)
        self.assertNotEqual(status, 0)
        self.assertTrue(text.startswith("FAIL:"), text)
        self.assertFalse(retained)

    def test_optimization_keeps_state_validation(self):
        status, text, retained = self.run_probe("running", 0, True, optimized=True)
        self.assertNotEqual(status, 0)
        self.assertTrue(text.startswith("FAIL:"), text)
        self.assertTrue(retained)

    def test_cleanup_failure_cannot_leave_pass(self):
        status, text, retained = self.run_probe("stopped", 0, True, cleanup_failure=True)
        self.assertNotEqual(status, 0)
        self.assertTrue(text.startswith("FAIL:"), text)
        self.assertTrue(retained)

    def test_duplicate_state_rejected_under_optimization(self):
        with tempfile.TemporaryDirectory() as directory:
            evidence = Path(directory) / "state.json"
            evidence.write_text('{"state":"running","state":"stopped"}')
            result = subprocess.run(
                ["python3", str(ROOT / "scripts/check_installed_qualification.py"),
                 "state", str(evidence), "stopped"], capture_output=True,
                env={**os.environ, "PYTHONOPTIMIZE": "1"})
            self.assertNotEqual(result.returncode, 0)

    def test_invalid_identity_and_hook_rejected_under_optimization(self):
        with tempfile.TemporaryDirectory() as directory:
            evidence = Path(directory) / "record"
            cases = [
                ("receipt", 'oracle-version = "2026.10.2"\n', "2026.10.3"),
                ("hook", '{"schema_version":1,"event":"user_prompt_submit","decision":{"skip":true}}', "allow"),
                ("hook", '{"schema_version":1,"schema_version":1,"event":"user_prompt_submit","decision":{"skip":false}}', "allow"),
            ]
            for kind, data, expected in cases:
                with self.subTest(kind=kind, data=data):
                    evidence.write_text(data)
                    result = subprocess.run(
                        ["python3", str(ROOT / "scripts/check_installed_qualification.py"),
                         kind, str(evidence), expected], capture_output=True,
                        env={**os.environ, "PYTHONOPTIMIZE": "1"})
                    self.assertNotEqual(result.returncode, 0)

    def test_each_restart_requires_stopped_observation(self):
        for label in ("restart", "hook"):
            stopped = SOURCE.index(f'require_state stopped "$evidence/status-before-{label}.json"')
            resumed = SOURCE.index('default start', stopped) if label == "restart" else SOURCE.index('"$plugin/bin/aos-up" hook', stopped)
            self.assertLess(stopped, resumed)


if __name__ == "__main__":
    unittest.main()
