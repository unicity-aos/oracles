#!/usr/bin/env python3
"""Fail-closed producer, bundle and actual daemon-identity qualification checks."""
import copy
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
from unittest import mock

import oracle_rc1_runtime as rc


class ProducerTests(unittest.TestCase):
    def setUp(self):
        self.run = {"id": rc.RUN, "head_sha": rc.SOURCE, "repository": {"full_name": rc.REPOSITORY},
                    "event": "push", "head_branch": rc.TAG, "path": ".github/workflows/release.yml",
                    "conclusion": "failure"}
        self.ref = {"object": {"type": "tag", "sha": rc.TAG_OBJECT}}
        self.tag = {"sha": rc.TAG_OBJECT, "tag": rc.TAG,
                    "object": {"type": "commit", "sha": rc.SOURCE},
                    "verification": {"verified": True, "reason": "valid"}}
        self.artifact = {"id": rc.ARTIFACT, "name": f"binary-{rc.TARGET}", "expired": False,
                         "digest": "sha256:" + rc.ZIP_SHA256,
                         "workflow_run": {"id": rc.RUN, "head_sha": rc.SOURCE}}
        self.jobs = [{"name": f"Build ({rc.TARGET})", "head_sha": rc.SOURCE, "conclusion": "success"}]

    def check(self):
        rc.authenticate(self.run, self.ref, self.tag, self.artifact, self.jobs)

    def test_successful_linux_build_is_independent_of_failed_darwin(self):
        self.check()

    def test_changed_source_repository_event_or_workflow_rejected(self):
        original = self.run.copy()
        for key, value in [("id", rc.RUN + 1), ("head_sha", "0" * 40),
                           ("repository", {"full_name": "other/astrid"}),
                           ("event", "pull_request"), ("head_branch", "main"),
                           ("path", ".github/workflows/other.yml")]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                self.run = {**original, key: value}
                self.check()

    def test_moved_or_unsigned_tag_rejected(self):
        original = copy.deepcopy(self.tag)
        for value in [{**original, "sha": "0" * 40},
                      {**original, "object": {"type": "commit", "sha": "0" * 40}},
                      {**original, "verification": {"verified": False, "reason": "unsigned"}},
                      {**original, "verification": {"verified": True, "reason": "unsigned"}}]:
            with self.subTest(value=value), self.assertRaises(ValueError):
                self.tag = value
                self.check()
        self.tag = original
        self.ref["object"]["sha"] = "0" * 40
        with self.assertRaises(ValueError):
            self.check()

    def test_artifact_and_build_mutations_rejected(self):
        original = copy.deepcopy(self.artifact)
        for key, value in [("id", rc.ARTIFACT + 1), ("expired", True), ("digest", "sha256:" + "0" * 64),
                           ("workflow_run", {"id": rc.RUN + 1, "head_sha": rc.SOURCE}),
                           ("workflow_run", {"id": rc.RUN, "head_sha": "0" * 40})]:
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                self.artifact = {**original, key: value}
                self.check()
        self.artifact = original
        for jobs in [[], self.jobs * 2, [{**self.jobs[0], "conclusion": "failure"}],
                     [{**self.jobs[0], "head_sha": "0" * 40}]]:
            with self.subTest(jobs=jobs), self.assertRaises(ValueError):
                self.jobs = jobs
                self.check()

    def test_cross_repository_permission_denial_is_not_ignored(self):
        denied = subprocess.CompletedProcess(["gh"], 403, "", "Resource not accessible by integration")
        with mock.patch.object(rc.subprocess, "run", return_value=denied):
            with self.assertRaisesRegex(ValueError, "Actions read failed"):
                rc.api(f"actions/artifacts/{rc.ARTIFACT}")


class BundleAndProcessTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.archive = self.root / rc.ARCHIVE
        self.bin_dir = self.root / "bin"
        self.bin_dir.mkdir(mode=0o700)
        with tarfile.open(self.archive, "w:gz") as archive:
            for name in rc.BINARIES:
                content = (name + " fixture bytes").encode()
                member = tarfile.TarInfo(f"{rc.ROOT}/{name}")
                member.size, member.mode = len(content), 0o700
                archive.addfile(member, io.BytesIO(content))
                path = self.bin_dir / name
                path.write_bytes(content)
                path.chmod(0o700)
        self.digest_patch = mock.patch.object(rc, "ARCHIVE_SHA256", rc.sha256(self.archive))
        self.digest_patch.start()
        self.proc = self.root / "proc"
        process = self.proc / "42"
        process.mkdir(parents=True)
        (process / "exe").symlink_to(self.bin_dir / "astrid-daemon")
        self.status = {"state": "running", "runtime_version": rc.VERSION, "pid": 42}

    def tearDown(self):
        self.digest_patch.stop()
        self.temporary.cleanup()

    def binding(self, status=None):
        binary, hashes = rc.verify_staged(self.root)
        return rc.process_binding(binary, hashes, self.status if status is None else status, self.proc)

    def test_complete_bundle_and_real_file_identity_pass(self):
        record = self.binding()
        self.assertEqual(record["pid"], 42)
        self.assertEqual(record["daemon_sha256"], rc.sha256(self.bin_dir / "astrid-daemon"))

    def test_mutated_archive_or_binary_rejected(self):
        binary = self.bin_dir / "astrid-daemon"
        original = binary.read_bytes()
        binary.write_bytes(b"different daemon")
        with self.assertRaisesRegex(ValueError, "staged RC tool changed"):
            self.binding()
        binary.write_bytes(original)
        self.archive.write_bytes(b"different archive")
        with self.assertRaisesRegex(ValueError, "archive differs"):
            self.binding()

    def test_stopped_wrong_version_or_invalid_pid_rejected(self):
        for status in [{**self.status, "state": "stopped"},
                       {**self.status, "runtime_version": "2026.10.1"},
                       {**self.status, "pid": True}, {**self.status, "pid": 0}, []]:
            with self.subTest(status=status), self.assertRaises(ValueError):
                self.binding(status)

    def test_wrong_live_executable_or_owner_rejected(self):
        executable = self.proc / "42/exe"
        executable.unlink()
        executable.symlink_to(self.bin_dir / "astrid")
        with self.assertRaisesRegex(ValueError, "authenticated RC companion"):
            self.binding()
        executable.unlink()
        executable.symlink_to(self.bin_dir / "astrid-daemon")
        with mock.patch.object(rc.os, "getuid", return_value=os.getuid() + 1):
            with self.assertRaisesRegex(ValueError, "qualification user"):
                self.binding()

    def test_missing_or_redirected_companion_rejected(self):
        binary = self.bin_dir / "astrid-build"
        binary.unlink()
        with self.assertRaises(ValueError):
            self.binding()
        binary.symlink_to(self.bin_dir / "astrid")
        with self.assertRaises(ValueError):
            self.binding()

    def test_redirected_archive_member_rejected(self):
        with tarfile.open(self.archive, "w:gz") as archive:
            member = tarfile.TarInfo(f"{rc.ROOT}/astrid")
            member.type, member.linkname = tarfile.SYMTYPE, "/outside"
            archive.addfile(member)
        with mock.patch.object(rc, "ARCHIVE_SHA256", rc.sha256(self.archive)):
            with self.assertRaisesRegex(ValueError, "redirected or special"):
                rc.archive_members(self.archive)

    def test_duplicate_status_fields_do_not_produce_binding_receipt(self):
        status = self.root / "status.json"
        status.write_text('{"state":"stopped","state":"running"}')
        output = self.root / "binding.json"
        with self.assertRaisesRegex(ValueError, "duplicate JSON field"):
            rc.record_binding(self.root, status, output)
        self.assertFalse(output.exists())


    def test_restart_binding_requires_replacement_pid(self):
        status = self.root / "status.json"
        status.write_text(json.dumps(self.status))
        previous = self.root / "previous.json"
        output = self.root / "binding.json"
        version = subprocess.CompletedProcess(["astrid"], 0,
                    json.dumps({"version": rc.VERSION, "commit": rc.SOURCE}), "")
        original = rc.process_binding
        def bind(binary, hashes, state):
            return original(binary, hashes, state, self.proc)
        with mock.patch.object(rc, "process_binding", side_effect=bind), mock.patch.object(
                rc.subprocess, "run", return_value=version):
            previous.write_text('{"pid":42}')
            with self.assertRaisesRegex(ValueError, "replace the previous daemon PID"):
                rc.record_binding(self.root, status, output, previous)
            self.assertFalse(output.exists())
            previous.write_text('{"pid":41}')
            rc.record_binding(self.root, status, output, previous)
            self.assertEqual(json.loads(output.read_text())["pid"], 42)


class LifecycleSeamTests(unittest.TestCase):
    def test_override_is_selected_only_after_normal_prior_provisioning(self):
        script = (Path(__file__).parent / "qualify-installed-release.sh").read_text()
        reset = script.index("unset UNICITY_AOS_RUNTIME_BIN")
        baseline = script.index('sh "$work/base-install.sh"')
        prior = script.index('receipt "$evidence/prior-receipt.toml" 2026.10.2')
        override = script.index('export UNICITY_AOS_RUNTIME_BIN="$rc1_bin/astrid"')
        candidate = script.index('install_candidate >"$evidence/upgrade.log"')
        self.assertLess(reset, baseline)
        self.assertLess(baseline, prior)
        self.assertLess(prior, override)
        self.assertLess(override, candidate)
        for phase in ['before-upgrade', 'after-upgrade', 'after-restart', 'after-repair', 'after-hook']:
            self.assertIn('verify_rc1_binding ' + phase, script)
        self.assertIn('require_state stopped "$evidence/status-stable-before-rc1.json"', script)


class FailureDiagnosticTests(unittest.TestCase):
    def test_credential_and_prompt_are_redacted(self):
        token = "a" * 64
        raw = f'prompt="release smoke" token="{token}" Authorization: Bearer secret-bearer-value'
        redacted = rc.redact_diagnostic(raw, token)
        for secret in [token, "release smoke", "secret-bearer-value"]:
            self.assertNotIn(secret, redacted)
        self.assertIn("redacted", redacted)

    def test_telemetry_is_bounded_redacted_and_does_not_follow_links(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory) / "home"
            logs = home / "runtime/log"
            logs.mkdir(parents=True)
            evidence = Path(directory) / "evidence"
            evidence.mkdir()
            token = "a" * 64
            (logs / "astrid.2026-12-30.log").write_text("x" * (300 * 1024) + token)
            (logs / "keys.json").write_text("not telemetry")
            rc.collect_daemon_logs(home, evidence, token)
            output = (evidence / "rc1-hook-failure-telemetry-0.log").read_text()
            self.assertNotIn(token, output)
            self.assertLessEqual(len(output), 256 * 1024)
            self.assertEqual(len(list(evidence.iterdir())), 1)
            (logs / "astrid.2026-12-31.log").symlink_to(logs / "keys.json")
            with self.assertRaises(OSError):
                rc.collect_daemon_logs(home, evidence, token)

    def test_missing_adapter_credential_does_not_mint_or_call_hook(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            evidence = root / "evidence"
            evidence.mkdir()
            home = root / "aos"
            status = subprocess.CompletedProcess(["aos"], 0, '{"state":"running"}', "")
            def binding(bundle, status_path, output):
                output.write_text('{"pid":42}')
            with mock.patch.object(rc.subprocess, "run", return_value=status) as run, mock.patch.object(
                    rc, "record_binding", side_effect=binding):
                rc.diagnose_hook(root / "bundle", home, root, evidence)
            report = json.loads((evidence / "hook-direct-diagnostic.json").read_text())
            self.assertIn("existing private session credential is unavailable", report["diagnostic_error"])
            self.assertNotIn("exit", report)
            self.assertEqual(run.call_count, 1)
            self.assertFalse((home / "cache").exists())

    def test_successful_diagnostic_cannot_mask_failed_strict_adapter(self):
        source = (Path(__file__).parent / "qualify-installed-release.sh").read_text()
        block = source[source.index("hook_status=0"):source.index('python3 "$checker" hook')]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            plugin = root / "plugin/bin"
            plugin.mkdir(parents=True)
            adapter = plugin / "aos-up"
            adapter.write_text('#!/bin/sh\necho "AOS rejected hook" >&2\nexit 7\n')
            adapter.chmod(0o700)
            script = ('set -euo pipefail\nplugin=$1; evidence=$2; rc1_bundle=$2; '
                      'rc1_checker=unused; AOS_HOME=$2\n'
                      'python3() { printf called > "$evidence/diagnostic-called"; return 0; }\n'
                      + block + '\nprintf PASS > "$evidence/wrong-pass"\n')
            result = subprocess.run(["bash", "-c", script, "diagnostic-contract", str(root / "plugin"), str(root)],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 7)
            self.assertTrue((root / "diagnostic-called").exists())
            self.assertFalse((root / "wrong-pass").exists())


if __name__ == "__main__":
    unittest.main()
