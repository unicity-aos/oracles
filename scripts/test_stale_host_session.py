#!/usr/bin/env python3
"""A stale Oracle pack must not contact aos from a host session."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parent.parent
NOTICE = "aos-up: Unicity AOS was upgraded; restart this host session"
HOSTS = {
    "claude": {
        "plugin": "claude",
        "principal": "claude-code",
        "marker": (".claude-plugin", "plugin.json"),
        "hook": ("hook", "user_prompt_submit"),
        "session_hook": ("hook", "session_start"),
        "mcp": ("--principal", "claude-code"),
        "fail_closed": "ASTRID_HOST_HOOK_FAIL_CLOSED",
    },
    "grok": {
        "plugin": "grok",
        "principal": "grok-code",
        "marker": (".grok-plugin", "plugin.json"),
        "hook": ("hook", "user_prompt_submit"),
        "session_hook": ("hook", "session_start"),
        "mcp": ("--principal", "grok-code"),
        "fail_closed": "ASTRID_HOST_HOOK_FAIL_CLOSED",
    },
    "codex": {
        "plugin": "unicity-aos",
        "principal": "codex-code",
        "marker": None,
        "hook": ("codex", "hook", "user_prompt_submit"),
        "session_hook": ("codex", "hook", "session_start"),
        "mcp": ("--principal", "codex-code"),
        "fail_closed": "ASTRID_CODEX_HOOK_FAIL_CLOSED",
    },
}


def commit_receipt(home: Path, host: str, target: str | None) -> None:
    root = home / "extensions" / "oracles" / host
    root.mkdir(parents=True, exist_ok=True)
    current = root / "current"
    if current.exists() or current.is_symlink():
        current.unlink()
    if target is not None:
        current.symlink_to(target)


class StaleHostSession(unittest.TestCase):
    def test_version_key_matches_the_installer(self) -> None:
        lib = ROOT / "plugins/common/bin/lib-aos-generation.sh"
        older = (
            ("2026.9.1", "2026.10.2"),
            ("2026.10.2", "2026.10.3"),
            ("2026.10.2-rc.9", "2026.10.2"),
            ("2026.10.2-rc.1", "2026.10.2-rc.2"),
            ("2026.9.4-rc.1", "2026.9.4"),
        )
        not_older = (
            ("2026.10.2", "2026.10.2"),
            ("2026.10.3", "2026.10.2"),
            ("2026.10.2", "2026.10.2-rc.9"),
            ("2026.10.2-rc.2", "2026.10.2-rc.1"),
            ("2026.10.0", "2026.9.4"),
        )
        invalid = (("2026.09.1", "2026.10.2"), ("2026.10.2", "2026.10.2-rc.0"))
        for left, right in older:
            self.assertEqual(self.version_status(lib, left, right), 0, (left, right))
        for left, right in not_older:
            self.assertEqual(self.version_status(lib, left, right), 1, (left, right))
        for left, right in invalid:
            self.assertEqual(self.version_status(lib, left, right), 2, (left, right))

    def test_vendored_generation_helper_matches_common(self) -> None:
        common = (ROOT / "plugins/common/bin/lib-aos-generation.sh").read_bytes()
        for host in ("claude", "grok", "unicity-aos"):
            copy = ROOT / "plugins" / host / "bin" / "lib-aos-generation.sh"
            self.assertTrue(copy.is_file(), str(copy))
            self.assertFalse(copy.is_symlink(), str(copy))
            self.assertEqual(copy.read_bytes(), common, str(copy))

    def test_stale_hooks_notice_once_and_do_not_call_aos(self) -> None:
        for host in HOSTS:
            with self.subTest(host=host):
                self.assert_stale_hook(host)

    def test_equal_newer_and_unreadable_receipts_are_not_stale(self) -> None:
        for host in HOSTS:
            for label, target in (
                ("equal", "releases/2026.10.2"),
                ("newer-plugin", "releases/2026.9.1"),
                ("stable-newer-than-rc", "releases/2026.10.2-rc.9"),
                ("missing", None),
                ("invalid-name", "releases/not-a-version"),
                ("nested", "releases/2026.10.3/extra"),
                ("absolute", "/tmp/releases/2026.10.3"),
            ):
                with self.subTest(host=host, receipt=label):
                    self.assert_hook_calls_aos(host, target)

    def test_release_candidate_snapshot_is_stale_against_its_stable_receipt(self) -> None:
        for host in ("claude", "codex"):
            with self.subTest(host=host):
                self.assert_stale_hook(host, plugin_version="2026.10.2-rc.1", receipt="2026.10.2")

    def test_stale_startup_exits_before_aos_or_the_installer(self) -> None:
        for host, spec in HOSTS.items():
            commands = [spec["mcp"]]
            if host == "codex":
                commands.extend((("mcp", "serve"), ("codex", "ensure-principal")))
            for command in commands:
                with self.subTest(host=host, command=command):
                    result, log = self.run_plugin(
                        host, command, "releases/2026.10.3", timeout=5,
                        expect_no_runtime=True,
                    )
                    self.assertEqual(result.returncode, 1, (result.returncode, result.stderr))
                    self.assertEqual(result.stdout, "")
                    self.assertIn(NOTICE, result.stderr)
                    self.assertNotIn("installer", log)
                    self.assertEqual(log.strip(), "")

    def test_missing_claude_receipt_still_provisions_without_a_stale_notice(self) -> None:
        result, log = self.run_plugin(
            "claude", HOSTS["claude"]["mcp"], None,
            timeout=8, extra={"AOS_MCP_STARTUP_TIMEOUT_SECS": "3"},
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn(NOTICE, result.stderr)
        self.assertIn("startup timed out", result.stderr)
        self.assertIn("installer", log)

    def test_equal_claude_startup_still_reaches_aos(self) -> None:
        result, log = self.run_plugin(
            "claude", HOSTS["claude"]["mcp"], "releases/2026.10.2",
            timeout=5, pack_version="2026.10.2",
        )
        self.assertEqual(result.returncode, 0, (result.returncode, result.stderr))
        self.assertNotIn(NOTICE, result.stderr)
        self.assertNotIn("installer", log)
        self.assertIn("mcp serve", log)

    def version_status(self, lib: Path, left: str, right: str) -> int:
        script = f'. "{lib}"; aos_oracle_version_older "$1" "$2"'
        result = subprocess.run(
            ["sh", "-c", script, "compare", left, right],
            text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5,
            check=False,
        )
        self.assertEqual(result.stderr, "", result.stderr)
        return result.returncode

    def assert_stale_hook(self, host: str, plugin_version: str = "2026.10.2",
                          receipt: str = "2026.10.3") -> None:
        spec = HOSTS[host]
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            home, plugin, fake, log = self.stage(
                root, host, plugin_version, f"releases/{receipt}",
            )
            first = self.invoke(plugin, home, fake, log, spec["hook"], "sess-one")
            second = self.invoke(plugin, home, fake, log, spec["hook"], "sess-one")
            other = self.invoke(plugin, home, fake, log, spec["session_hook"], "sess-two")
            closed = self.invoke(
                plugin, home, fake, log, spec["hook"], "sess-three",
                extra={spec["fail_closed"]: "1"},
            )
            for result in (first, second, other, closed):
                self.assertEqual(result.returncode, 0, (result.returncode, result.stderr))
                self.assertEqual(result.stdout, "")
            self.assertEqual(first.stderr.strip(), NOTICE)
            self.assertEqual(second.stderr, "")
            self.assertEqual(other.stderr.strip(), NOTICE)
            self.assertEqual(closed.stderr.strip(), NOTICE)
            self.assertFalse(log.exists(), log.read_text() if log.exists() else "")
            notices = home / "cache/oracles/stale-notices" / host
            for session in ("sess-one", "sess-two", "sess-three"):
                self.assertTrue((notices / session).is_dir(), session)
            derived = self.invoke(
                plugin, home, fake, log, spec["hook"], None,
                payload='{"session_id":"host-session"}\n',
            )
            self.assertEqual(derived.returncode, 0, derived.stderr)
            self.assertEqual(derived.stderr.strip(), NOTICE)
            digest = hashlib.sha256(b"host-session").hexdigest()
            self.assertTrue((notices / f"{host}-{digest}").is_dir())
            self.assertFalse((home / "runtime").exists(), host)

    def assert_hook_calls_aos(self, host: str, target: str | None) -> None:
        spec = HOSTS[host]
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            home, plugin, fake, log = self.stage(root, host, "2026.10.2", target)
            result = self.invoke(plugin, home, fake, log, spec["hook"], "sess-one")
            self.assertEqual(result.returncode, 0, (result.returncode, result.stderr))
            self.assertNotIn(NOTICE, result.stderr)
            self.assertIn("hook", log.read_text())
            self.assertNotIn("installer", log.read_text())

    def run_plugin(self, host: str, args: tuple[str, ...], target: str | None,
                   timeout: float, extra: dict[str, str] | None = None,
                   pack_version: str | None = None,
                   expect_no_runtime: bool = False) -> tuple[subprocess.CompletedProcess[str], str]:
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            home, plugin, fake, log = self.stage(root, host, "2026.10.2", target)
            if pack_version is not None:
                receipt = home / "extensions/oracles" / host / "Pack.lock"
                receipt.write_text(f'version = "{pack_version}"\n')
            result = self.invoke(
                plugin, home, fake, log, args, None, extra=extra, timeout=timeout,
            )
            if expect_no_runtime:
                self.assertFalse((home / "runtime").exists(), host)
            text = log.read_text() if log.exists() else ""
            return result, text

    def stage(self, root: Path, host: str, version: str, target: str | None):
        spec = HOSTS[host]
        home = root / "home" / ".aos"
        home.mkdir(parents=True)
        commit_receipt(home, host, target)
        plugin = root / "plugin"
        bindir = plugin / "bin"
        bindir.mkdir(parents=True)
        source = ROOT / "plugins" / spec["plugin"] / "bin"
        for name in ("aos-up", "lib-aos-resolve.sh", "lib-aos-generation.sh"):
            shutil.copy(source / name, bindir / name)
            (bindir / name).chmod(0o755)
        installer = bindir / "aos-install"
        installer.write_text(
            "#!/bin/sh\nprintf 'installer %s\\n' \"$*\" >> \"$AOS_CALL_LOG\"\nexit 0\n"
        )
        installer.chmod(0o700)
        (plugin / ".aos-oracle-version").write_text(version + "\n")
        if spec["marker"] is not None:
            directory, filename = spec["marker"]
            marker = plugin / directory
            marker.mkdir()
            (marker / filename).write_text("{}\n")
        fake = root / "aos"
        log = root / "calls"
        fake.write_text(
            "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$AOS_CALL_LOG\"\nexit 0\n"
        )
        fake.chmod(0o700)
        return home, plugin, fake, log

    def invoke(self, plugin: Path, home: Path, fake: Path, log: Path,
               args: tuple[str, ...], session: str | None,
               payload: str = "{}\n", extra: dict[str, str] | None = None,
               timeout: float = 8,
               command: list[str] | None = None) -> subprocess.CompletedProcess[str]:
        env = {
            "HOME": str(home.parent),
            "AOS_HOME": str(home),
            "AOS_BIN": str(fake),
            "AOS_CALL_LOG": str(log),
            "AOS_PLUGIN_ROOT": str(plugin),
            "CLAUDE_PLUGIN_ROOT": str(plugin),
            "GROK_PLUGIN_ROOT": str(plugin),
            "CODEX_PLUGIN_ROOT": str(plugin),
            "PLUGIN_ROOT": str(plugin),
            "PATH": "/usr/bin:/bin",
            "TMPDIR": str(home.parent.parent),
        }
        if session is not None:
            env["ASTRID_SESSION_ID"] = session
        if extra:
            env.update(extra)
        return subprocess.run(
            command if command is not None else [str(plugin / "bin/aos-up"), *args],
            cwd=home.parent.parent,
            env=env,
            input=payload,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout,
            check=False,
        )



    def test_registered_native_hooks_notice_once_and_do_not_deny(self) -> None:
        events = ("user_prompt_submit", "pre_tool_use", "session_start")
        for host in HOSTS:
            with self.subTest(host=host), tempfile.TemporaryDirectory() as scratch:
                home, plugin, fake, log = self.stage(
                    Path(scratch), host, "2026.10.2", "releases/2026.10.3",
                )
                self.copy_plugin_script(plugin, host, "aos-native-hook")
                for event in events:
                    session = "sess-native-" + event
                    command = [sys.executable, str(plugin / "bin/aos-native-hook"), host, event]
                    first = self.invoke(
                        plugin, home, fake, log, (), session, command=command,
                    )
                    second = self.invoke(
                        plugin, home, fake, log, (), session, command=command,
                    )
                    self.assertEqual(first.returncode, 0, (event, first.stderr))
                    self.assertEqual(second.returncode, 0, (event, second.stderr))
                    self.assertEqual(json.loads(first.stdout), {}, event)
                    self.assertEqual(json.loads(second.stdout), {}, event)
                    self.assertEqual(first.stderr.strip(), NOTICE, event)
                    self.assertEqual(second.stderr, "", event)
                    self.assertNotIn("could not be checked", first.stdout)
                    self.assertNotIn("could not be delivered", first.stderr)
                    self.assertNotIn("permissionDecision", first.stdout)
                    self.assertNotIn('"decision":"block"', first.stdout)
                self.assertFalse(log.exists(), log.read_text() if log.exists() else "")
                self.assertFalse((home / "runtime").exists(), host)

    def test_stale_native_hook_without_a_session_does_not_deny(self) -> None:
        payloads = ('{"tool_name":"Bash"}\n', "")
        for host in HOSTS:
            for payload in payloads:
                with self.subTest(host=host, payload=bool(payload)), tempfile.TemporaryDirectory() as scratch:
                    home, plugin, fake, log = self.stage(
                        Path(scratch), host, "2026.10.2", "releases/2026.10.3",
                    )
                    self.copy_plugin_script(plugin, host, "aos-native-hook")
                    command = [
                        sys.executable,
                        str(plugin / "bin/aos-native-hook"),
                        host,
                        "pre_tool_use",
                    ]
                    result = self.invoke(
                        plugin, home, fake, log, (), None,
                        payload=payload, command=command,
                    )
                    self.assertEqual(result.returncode, 0, (host, result.returncode, result.stdout, result.stderr))
                    self.assertEqual(json.loads(result.stdout), {}, (host, result.stdout))
                    self.assertEqual(result.stderr.strip(), NOTICE, (host, result.stderr))
                    self.assertNotIn("could not be checked", result.stdout)
                    self.assertNotIn("permissionDecision", result.stdout)
                    self.assertFalse(log.exists(), log.read_text() if log.exists() else "")
                    self.assertFalse((home / "runtime").exists(), host)

    def test_current_native_hook_without_a_session_still_denies(self) -> None:
        for payload in ('{"tool_name":"Bash"}\n', ""):
            with self.subTest(payload=bool(payload)), tempfile.TemporaryDirectory() as scratch:
                home, plugin, fake, log = self.stage(
                    Path(scratch), "claude", "2026.10.2", "releases/2026.10.2",
                )
                self.copy_plugin_script(plugin, "claude", "aos-native-hook")
                result = self.invoke(
                    plugin, home, fake, log, (), None,
                    payload=payload,
                    command=[
                        sys.executable,
                        str(plugin / "bin/aos-native-hook"),
                        "claude",
                        "pre_tool_use",
                    ],
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("permissionDecision", result.stdout)
                self.assertIn("deny", result.stdout)
                self.assertNotIn(NOTICE, result.stderr)
                self.assertFalse(log.exists(), log.read_text() if log.exists() else "")

    def test_current_native_hook_still_reaches_aos(self) -> None:
        with tempfile.TemporaryDirectory() as scratch:
            home, plugin, fake, log = self.stage(
                Path(scratch), "claude", "2026.10.2", "releases/2026.10.2",
            )
            self.copy_plugin_script(plugin, "claude", "aos-native-hook")
            result = self.invoke(
                plugin, home, fake, log, (), "sess-current",
                command=[sys.executable, str(plugin / "bin/aos-native-hook"), "claude", "user_prompt_submit"],
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn(NOTICE, result.stderr)
            self.assertIn("status --json", log.read_text())
            self.assertNotIn("update --check", log.read_text())

    def test_stale_session_start_does_not_call_aos(self) -> None:
        scripts = {"claude": "aos-mcp-start", "grok": "aos-mcp-start", "codex": "aos-codex-mcp"}
        for host, script in scripts.items():
            with self.subTest(host=host), tempfile.TemporaryDirectory() as scratch:
                home, plugin, fake, log = self.stage(
                    Path(scratch), host, "2026.10.2", "releases/2026.10.3",
                )
                self.install_session_launcher(plugin, host)
                command = [sys.executable, str(plugin / "bin" / script), "--hook"]
                first = self.invoke(plugin, home, fake, log, (), "sess-start", payload="", command=command)
                second = self.invoke(plugin, home, fake, log, (), "sess-start", payload="", command=command)
                self.assertEqual(first.returncode, 0, first.stderr)
                self.assertEqual(second.returncode, 0, second.stderr)
                self.assertEqual(first.stderr.strip(), NOTICE)
                self.assertEqual(second.stderr, "")
                for result in (first, second):
                    output = json.loads(result.stdout)["hookSpecificOutput"]
                    self.assertEqual(output["hookEventName"], "SessionStart")
                    self.assertIn("restart this host session", output["additionalContext"])
                self.assert_no_update_check(home, log)
                self.assertTrue((home / "cache/oracles/stale-notices" / host / "sess-start").is_dir())

    def test_current_session_start_still_checks_for_updates(self) -> None:
        for host, script in (("claude", "aos-mcp-start"), ("codex", "aos-codex-mcp")):
            with self.subTest(host=host), tempfile.TemporaryDirectory() as scratch:
                home, plugin, fake, log = self.stage(
                    Path(scratch), host, "2026.10.2", "releases/2026.10.2",
                )
                self.install_session_launcher(plugin, host)
                result = self.invoke(
                    plugin, home, fake, log, (), "sess-current", payload="",
                    command=[sys.executable, str(plugin / "bin" / script), "--hook"],
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn(NOTICE, result.stderr)
                self.assertNotIn("restart this host session", result.stdout)
                self.assert_update_check(log)

    def copy_plugin_script(self, plugin: Path, host: str, name: str) -> None:
        source = ROOT / "plugins" / HOSTS[host]["plugin"] / "bin" / name
        dest = plugin / "bin" / name
        shutil.copy(source, dest)
        dest.chmod(0o755)

    def install_session_launcher(self, plugin: Path, host: str) -> None:
        for name in ("aos-mcp-start", "aos-update-check", "lib-aos-generation.sh"):
            self.copy_plugin_script(plugin, host, name)
        if host == "codex":
            self.copy_plugin_script(plugin, host, "aos-codex-mcp")
            marker = plugin / ".codex-plugin"
            marker.mkdir()
            (marker / "plugin.json").write_text("{}\n")

    def assert_no_update_check(self, home: Path, log: Path) -> None:
        time.sleep(3)
        text = log.read_text() if log.exists() else ""
        self.assertNotIn("update --check", text)
        self.assertEqual(text.strip(), "")
        self.assertFalse((home / "update" / "host-update-check").exists())
        self.assertFalse((home / "runtime").exists())

    def assert_update_check(self, log: Path) -> None:
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            if log.exists() and "update --check" in log.read_text():
                return
            time.sleep(0.05)
        self.assertIn("update --check", log.read_text() if log.exists() else "")


if __name__ == "__main__":
    unittest.main()
