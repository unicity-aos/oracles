#!/usr/bin/env python3
"""Execute the shipped refusal boundary without host accounts or live homes."""

import json
import os
import runpy
import signal
from pathlib import Path
import shutil
import shlex
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parent.parent
CODEC = runpy.run_path(str(ROOT / "plugins/common/bin/aos-native-hook"))


def reply(event, skip=False, ask=False, context=None):
    return {"schema_version": 1, "event": event,
            "decision": {"skip": skip, "ask": ask, "reason": "policy"}, "context": context}


def emit(value):
    return "printf '%s' " + shlex.quote(json.dumps(value)) + "\n"


class NativeHookDelivery(unittest.TestCase):
    def test_grok_passive_hooks_do_not_claim_decision_or_context_authority(self):
        for event in ("session_start", "subagent_start", "user_prompt_submit",
                      "post_tool_use", "post_tool_use_failure"):
            with self.subTest(event=event):
                self.assertEqual(CODEC["hook_contract"]("grok", event)[2], "observe")
                self.assertEqual(CODEC["native_output"]("grok", event,
                    reply(event, skip=True, context="ignored by native host")), {})

    def test_native_hooks_never_provision_or_probe_capsules(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            home = root / "aos"
            (home / "runtime").mkdir(parents=True)
            fake = root / "aos-fixture"
            log = root / "calls"
            fake.write_text(
                f'#!{sys.executable}\nimport json, os, sys\n'
                'with open(os.environ["HOOK_TEST_LOG"], "a") as log: log.write(" ".join(sys.argv[1:])+"\\n")\n'
                'if sys.argv[1:] == ["status", "--json"]:\n print(json.dumps({"state":"running"})); sys.exit(0)\n'
                'assert "hook" in sys.argv\nsys.stdin.read()\n'
                'event=sys.argv[sys.argv.index("--event")+1]\n'
                'print(json.dumps({"schema_version":1,"event":event,"decision":{"skip":False},"context":None}))\n'
            )
            fake.chmod(0o700)
            env = {key: value for key, value in os.environ.items()
                   if not key.startswith(("AOS_", "ASTRID_", "CODEX_", "PLUGIN_"))}
            expected = 0
            for host, directory in (("codex", "unicity-aos"), ("claude", "claude"), ("grok", "grok")):
                plugin = ROOT / "plugins" / directory
                env.update(AOS_HOME=str(home), AOS_BIN=str(fake), AOS_PLUGIN_ROOT=str(plugin),
                           ASTRID_HOOK_TOKEN="e" * 64, HOOK_TEST_LOG=str(log), TMPDIR=scratch)
                env.pop("AOS_HOST", None)
                env.pop("GROK_PLUGIN_ROOT", None)
                env[host.upper() + "_PLUGIN_ROOT"] = str(plugin)
                for event, (_, _, mode) in CODEC["hook_inventory"](host).items():
                    if mode == "worktree":
                        continue
                    with self.subTest(host=host, event=event):
                        result = subprocess.run(
                            [sys.executable, str(plugin / "bin/aos-native-hook"), host, event],
                            input='{"session_id":"native-only"}', env=env, cwd=root,
                            capture_output=True, text=True, timeout=12,
                        )
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(json.loads(result.stdout), {})
                        expected += 1
            calls = log.read_text().splitlines()
            deliveries = [call for call in calls if " hook " in call]
            self.assertEqual(len(deliveries), expected, calls)
            self.assertEqual(expected, 58)
            self.assertTrue(all("--format json" in call for call in deliveries))
            self.assertTrue(all(call == "status --json" or call in deliveries for call in calls))

    def test_inventory_and_native_semantics_for_every_event(self):
        for host, count in (("claude", 33), ("codex", 12), ("grok", 15)):
            inventory = CODEC["hook_inventory"](host)
            self.assertEqual(len(inventory), count)
            for event, (name, canonical, mode) in inventory.items():
                with self.subTest(host=host, event=event):
                    self.assertTrue(canonical.replace("_", "").isalnum())
                    allowed = CODEC["native_output"](host, event, reply(event))
                    self.assertEqual(allowed, {})
                    denied = CODEC["native_output"](host, event, reply(event, skip=True))
                    self.assertTrue(CODEC["valid_output"](host, event, denied), denied)
                    if mode in ("observe", "context"):
                        self.assertEqual(denied, {})
                    elif mode in ("block", "exit2", "worktree"):
                        self.assertEqual(denied["decision"], "block")
                    elif mode == "continue":
                        self.assertIs(denied["continue"], False)
                    elif mode == "elicitation":
                        self.assertEqual(denied["hookSpecificOutput"]["action"], "decline")
                    else:
                        self.assertEqual(denied["hookSpecificOutput"]["hookEventName"], name)

    def test_registration_inventory_preserves_native_worktree_ownership(self):
        for host, directory, count in (("claude", "claude", 31), ("codex", "unicity-aos", 12), ("grok", "grok", 15)):
            hooks = json.loads((ROOT / "plugins" / directory / "hooks/hooks.json").read_text())["hooks"]
            inventory = CODEC["hook_inventory"](host)
            self.assertEqual(len(hooks), count)
            self.assertEqual(set(hooks), {name for name, _, mode in inventory.values() if mode != "worktree"})
            self.assertNotIn("WorktreeCreate", hooks)
            self.assertNotIn("WorktreeRemove", hooks)
            for event, (name, _, mode) in inventory.items():
                if mode == "worktree":
                    continue
                commands = [hook for group in hooks[name] for hook in group["hooks"]
                            if "aos-native-hook" in hook["command"]]
                self.assertEqual(len(commands), 1)
                self.assertIn(f' {host} {event}', commands[0]["command"])
                self.assertEqual(commands[0]["timeout"], 3 if mode in ("observe", "context") else 15)
            if host == "claude":
                self.assertNotIn("matcher", hooks["FileChanged"][0])

    def test_short_deadline_observation_does_not_block_the_host(self):
        started = time.monotonic()
        self.assertEqual(self.invoke("codex", "interrupt", "sleep 30\n"), {})
        self.assertLess(time.monotonic() - started, 3)

    def test_elicited_content_is_redacted_before_delivery(self):
        script = ('input=$(cat); case "$input" in *private-secret*) exit 1;; esac\n'
                  + emit(reply("elicitation_result")))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            helper = root / "aos-native-hook"
            shutil.copyfile(ROOT / "plugins/common/bin/aos-native-hook", helper)
            launcher = root / "aos-up"
            launcher.write_text("#!/bin/sh\nset -eu\n" + script)
            launcher.chmod(0o700)
            result = subprocess.run([sys.executable, str(helper), "claude", "elicitation_result"],
                input='{"session_id":"s","content":{"password":"private-secret"}}',
                text=True, capture_output=True, timeout=12)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout), {})

    def test_task_denial_uses_exit_two_and_stderr(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            helper = root / "aos-native-hook"
            shutil.copyfile(ROOT / "plugins/common/bin/aos-native-hook", helper)
            launcher = root / "aos-up"
            launcher.write_text("#!/bin/sh\ncat >/dev/null\n" + emit(reply("task_completed", skip=True)))
            launcher.chmod(0o700)
            result = subprocess.run([sys.executable, str(helper), "claude", "task_completed"],
                input='{}', text=True, capture_output=True, timeout=12)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(result.stdout, "")
            self.assertIn("policy", result.stderr)

    def invoke(self, host, event, script):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            helper = root / "aos-native-hook"
            shutil.copyfile(ROOT / "plugins/common/bin/aos-native-hook", helper)
            launcher = root / "aos-up"
            launcher.write_text("#!/bin/sh\nset -eu\ncat >/dev/null\n" + script)
            launcher.chmod(0o700)
            result = subprocess.run([sys.executable, str(helper), host, event],
                                    input='{"prompt":"test"}', text=True,
                                    capture_output=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stderr)
            return json.loads(result.stdout)

    def test_transport_errors_and_malformed_output_are_explicit_refusals(self):
        for host in ("claude", "codex", "grok"):
            for event in ("pre_tool_use", "user_prompt_submit"):
                for script in ("exit 1\n", "exit 0\n", "printf 'not JSON'\n", "printf '[]'\n",
                               "printf '%s' '{\"unexpected\":true}'\n",
                               "printf '%s' '{\"decision\":\"allow\"}'\n"):
                    with self.subTest(host=host, event=event, script=script):
                        value = self.invoke(host, event, script)
                        if event == "pre_tool_use":
                            self.assertEqual(value["hookSpecificOutput"]["permissionDecision"], "deny")
                        elif host == "grok":
                            self.assertEqual(value, {})  # Native prompt event is passive.
                        else:
                            self.assertEqual(value["decision"], "block")

    def test_native_decision_is_not_wrapped_as_context(self):
        for host in ("claude", "codex", "grok"):
            value = self.invoke(host, "pre_tool_use", emit(reply("pre_tool_use", skip=True)))
            self.assertEqual(value["hookSpecificOutput"]["permissionDecision"], "deny")
            self.assertNotIn("additionalContext", value["hookSpecificOutput"])
            self.assertEqual(self.invoke(host, "pre_tool_use", emit(reply("pre_tool_use"))), {})

    def test_host_specific_ask_and_context_are_oracle_owned(self):
        for host in ("claude", "codex", "grok"):
            value = self.invoke(host, "pre_tool_use", emit(reply("pre_tool_use", ask=True)))
            self.assertEqual(value["hookSpecificOutput"]["permissionDecision"],
                             "deny" if host == "codex" else "ask")
            contextual = CODEC["native_output"](host, "pre_tool_use",
                reply("pre_tool_use", skip=True, context="policy context"))
            self.assertEqual(contextual["hookSpecificOutput"]["additionalContext"], "policy context")
            self.assertTrue(CODEC["valid_output"](host, "pre_tool_use", contextual))
            prompt = self.invoke(host, "user_prompt_submit", emit(reply("user_prompt_submit", context="context")))
            self.assertEqual(prompt, {} if host == "grok" else {
                "hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":"context"}})
        for host in ("claude", "codex"):
            self.assertEqual(self.invoke(host, "permission_request", emit(reply("permission_request", ask=True))), {})

    def test_missing_mismatched_and_malformed_decisions_fail_closed(self):
        for value in [
            reply("wrong_event"),
            {**reply("pre_tool_use"), "decision":None},
            {**reply("pre_tool_use"), "decision":{"skip":"false"}},
            {**reply("pre_tool_use"), "schema_version":True},
            {**reply("pre_tool_use"), "decision":{"skip":False,"reason":"a"*4097}},
        ]:
            self.assertEqual(self.invoke("claude", "pre_tool_use", emit(value))
                             ["hookSpecificOutput"]["permissionDecision"], "deny")

    def test_timeout_is_explicit_refusal(self):
        self.assertEqual(self.invoke("claude", "pre_tool_use", "sleep 30\n")
                         ["hookSpecificOutput"]["permissionDecision"], "deny")

    def test_permission_request_uses_its_own_schema(self):
        for host in ("claude", "codex"):
            value = self.invoke(host, "permission_request", "exit 1\n")
            self.assertEqual(value["hookSpecificOutput"]["decision"]["behavior"], "deny")

    def test_registered_binding_hooks_use_the_refusal_boundary(self):
        for directory in ("claude", "grok", "unicity-aos"):
            hooks = json.loads((ROOT / "plugins" / directory / "hooks/hooks.json").read_text())["hooks"]
            for event in ("PreToolUse", "UserPromptSubmit"):
                commands = [hook["command"] for group in hooks[event] for hook in group["hooks"]]
                self.assertTrue(any("aos-native-hook" in command for command in commands))
            self.assertEqual((ROOT / "plugins" / directory / "bin/aos-native-hook").read_bytes(),
                             (ROOT / "plugins/common/bin/aos-native-hook").read_bytes())


class StoppedRuntimeRecovery(unittest.TestCase):
    """Exercise the packaged wrapper and launcher; fake only the external AOS CLI."""

    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        self.home = self.root / "aos"
        (self.home / "runtime").mkdir(parents=True)
        self.log = self.root / "calls"
        self.fake = self.root / "aos-fixture"
        self.fake.write_text(f'#!{sys.executable}\n' + '''
import json, os, pathlib, subprocess, sys, time
root = pathlib.Path(os.environ["RECOVERY_TEST_ROOT"])
args = sys.argv[1:]
with (root / "calls").open("a") as log:
    log.write(json.dumps({"args": args, "cwd": os.getcwd()}) + "\\n")
scenario = os.environ.get("RECOVERY_SCENARIO", "stopped")
if args == ["status", "--json"]:
    if scenario == "status-failed":
        sys.exit(1)
    if scenario == "status-residual" and not (root / "running").exists():
        print("aos: runtime status unavailable: could not connect to the local runtime: "
              "Failed to connect to Astrid daemon. Run astrid start to launch it.; "
              "stopped runtime contains unexpected state: .aos, bin, etc, keys, log, var, wit",
              file=sys.stderr)
        sys.exit(1)
    if scenario == "status-lock":
        print("aos: runtime status unavailable: could not connect to the local runtime: "
              "Failed to connect to Astrid daemon.; runtime lock is still held; "
              "stopped runtime contains unexpected state: var",
              file=sys.stderr)
        sys.exit(1)
    if scenario == "status-residual-stuck":
        print("aos: runtime status unavailable: could not connect to the local runtime: "
              "Failed to connect to Astrid daemon. Run astrid start to launch it.; "
              "stopped runtime contains unexpected state: var",
              file=sys.stderr)
        sys.exit(1)
    if scenario == "status-timeout":
        print("aos: runtime status unavailable: connection timed out; "
              "stopped runtime contains unexpected state: var",
              file=sys.stderr)
        sys.exit(1)
    if scenario == "status-unexpected-only":
        print("stopped runtime contains unexpected state: bin", file=sys.stderr)
        sys.exit(1)
    # Real 2026.10.1 confirm_stopped failures. They share the connect phrase
    # and do not contain the unexpected-state phrase or a live-runtime phrase,
    # so dropping that conjunct would start them.
    if scenario == "status-corrupt-lock":
        print("aos: runtime status unavailable: could not connect to the local runtime: "
              "Failed to connect to Astrid daemon. Run astrid start to launch it.; "
              "runtime lock is not a real regular file",
              file=sys.stderr)
        sys.exit(1)
    if scenario == "status-open-lock":
        print("aos: runtime status unavailable: could not connect to the local runtime: "
              "Failed to connect to Astrid daemon. Run astrid start to launch it.; "
              "could not open runtime lock: Permission denied",
              file=sys.stderr)
        sys.exit(1)
    if scenario == "status-runtime-shape":
        print("aos: runtime status unavailable: could not connect to the local runtime: "
              "Failed to connect to Astrid daemon. Run astrid start to launch it.; "
              "runtime state must be a real directory",
              file=sys.stderr)
        sys.exit(1)
    if scenario == "status-volume-mode":
        print("aos: runtime status unavailable: could not connect to the local runtime: "
              "Failed to connect to Astrid daemon. Run astrid start to launch it.; "
              "astrid.volume must use private mode 0600 (found 0644)",
              file=sys.stderr)
        sys.exit(1)
    # The outer timeout has no connect phrase. This one does, and names the
    # timeout inside that phrase, so the denylist is what refuses the start.
    if scenario == "status-connect-timeout":
        print("aos: runtime status unavailable: could not connect to the local runtime: "
              "connection timed out; "
              "stopped runtime contains unexpected state: var",
              file=sys.stderr)
        sys.exit(1)
    if scenario == "status-marker":
        print("aos: runtime status unavailable: could not connect to the local runtime: "
              "Failed to connect to Astrid daemon.; "
              "runtime coordination marker system.pid is still present; "
              "stopped runtime contains unexpected state: var",
              file=sys.stderr)
        sys.exit(1)
    if scenario == "status-inspect-lock":
        print("aos: runtime status unavailable: could not connect to the local runtime: "
              "Failed to connect to Astrid daemon.; "
              "could not inspect runtime lock: Permission denied; "
              "stopped runtime contains unexpected state: var",
              file=sys.stderr)
        sys.exit(1)
    if scenario == "status-inspect-marker":
        print("aos: runtime status unavailable: could not connect to the local runtime: "
              "Failed to connect to Astrid daemon.; "
              "could not inspect runtime marker system.pid: Permission denied; "
              "stopped runtime contains unexpected state: var",
              file=sys.stderr)
        sys.exit(1)
    if scenario == "status-invalid":
        print("not JSON"); sys.exit(0)
    if scenario == "status-duplicate":
        print('{"state":"running","state":"stopped"}'); sys.exit(0)
    print(json.dumps({"state": "starting" if scenario == "status-unknown" else
                     "running" if (root / "running").exists() else "stopped"}))
elif args in (["--principal", "default", "start"],
              ["--principal", "default", "start", "--ephemeral"]):
    assert sys.stdin.read() == "", "startup must not consume the event payload"
    if scenario == "start-failed":
        sys.exit(1)
    if scenario == "start-not-ready":
        sys.exit(0)
    if scenario == "concurrent-start":
        (root / "running").touch()
        sys.exit(1)  # Another launcher won the startup race.
    if scenario == "start-hung":
        time.sleep(30)
    if scenario == "detached":
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"],
                                 start_new_session=True)
        (root / "child-pid").write_text(str(child.pid))
    (root / "running").touch()
    print("startup diagnostic on stdout")
    print("startup diagnostic on stderr", file=sys.stderr)
elif len(args) > 2 and args[:3] == ["--principal", "claude-code", "hook"]:
    assert json.load(sys.stdin)["session_id"] == "recovery-test"
    if not (root / "running").exists():
        sys.exit(1)
    event = args[args.index("--event") + 1]
    print(json.dumps({"schema_version": 1, "event": event,
                      "decision": {"skip": scenario == "deny", "reason": "policy denied"},
                      "context": None}))
else:
    sys.exit(91)  # No installation, capsule probing, or raw Astrid dispatch.
''')
        self.fake.chmod(0o700)
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith(("AOS_", "ASTRID_", "CLAUDE_", "GROK_", "CODEX_", "PLUGIN_"))}
        plugin = ROOT / "plugins/claude"
        self.env.update(HOME=str(self.root), AOS_HOME=str(self.home), AOS_BIN=str(self.fake),
                        CLAUDE_PLUGIN_ROOT=str(plugin), AOS_PLUGIN_ROOT=str(plugin),
                        RECOVERY_TEST_ROOT=str(self.root), TMPDIR=str(self.root))
        self.addCleanup(self.stop_detached_child)

    def stop_detached_child(self):
        pid = self.root / "child-pid"
        if pid.exists():
            try:
                os.kill(int(pid.read_text()), signal.SIGKILL)
            except ProcessLookupError:
                pass

    def invoke(self, scenario="stopped", event="user_prompt_submit"):
        result = subprocess.run(
            [sys.executable, str(ROOT / "plugins/claude/bin/aos-native-hook"), "claude", event],
            input='{"session_id":"recovery-test","prompt":"hello"}',
            cwd=self.root, env=dict(self.env, RECOVERY_SCENARIO=scenario),
            text=True, capture_output=True, timeout=13,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def calls(self):
        return [json.loads(line)["args"] for line in self.log.read_text().splitlines()]

    def test_stopped_runtime_recovers_before_a_single_prompt_delivery(self):
        self.assertEqual(self.invoke(), {})
        calls = self.calls()
        self.assertEqual(calls[:2], [["status", "--json"],
                                   ["--principal", "default", "start"]])
        self.assertEqual(calls[2], ["status", "--json"])
        self.assertEqual(len(calls), 4, calls)
        self.assertEqual(calls[3][:3], ["--principal", "claude-code", "hook"])
        for line in self.log.read_text().splitlines():
            self.assertEqual(Path(json.loads(line)["cwd"]).resolve(), (self.home / "runtime").resolve())

    def test_running_runtime_is_not_restarted(self):
        (self.root / "running").touch()
        self.assertEqual(self.invoke(), {})
        self.assertEqual(self.calls()[0], ["status", "--json"])
        self.assertEqual(len(self.calls()), 2)

    def test_recovered_runtime_still_enforces_policy_denial(self):
        value = self.invoke("deny", "pre_tool_use")
        self.assertEqual(value["hookSpecificOutput"]["permissionDecision"], "deny")
        self.assertEqual(value["hookSpecificOutput"]["permissionDecisionReason"], "policy denied")
        self.assertEqual(len(self.calls()), 4)

    def test_residual_home_after_restart_starts_once_before_delivery(self):
        self.assertEqual(self.invoke("status-residual"), {})
        calls = self.calls()
        self.assertEqual(calls[:3], [["status", "--json"],
                                   ["--principal", "default", "start"],
                                   ["status", "--json"]])
        self.assertEqual(calls[3][:3], ["--principal", "claude-code", "hook"])
        self.assertEqual(len(calls), 4, calls)
        self.assertNotIn("--ephemeral", calls[1])
        joined = " ".join(calls[1])
        self.assertNotIn(".aos", joined)
        self.assertNotIn("unexpected", joined)

    def test_residual_status_that_stays_unavailable_does_not_deliver(self):
        value = self.invoke("status-residual-stuck")
        self.assertEqual(value["decision"], "block")
        self.assertIn("~/.aos/bin/aos start", value["reason"])
        self.assertEqual(self.calls(), [["status", "--json"],
                                      ["--principal", "default", "start"],
                                      ["status", "--json"]])

    def test_failed_or_invalid_status_never_starts_or_delivers(self):
        for scenario in ("status-failed", "status-invalid", "status-unknown",
                         "status-lock", "status-timeout", "status-unexpected-only",
                         "status-corrupt-lock", "status-open-lock", "status-runtime-shape",
                         "status-volume-mode", "status-connect-timeout", "status-marker",
                         "status-inspect-lock", "status-inspect-marker"):
            with self.subTest(scenario=scenario):
                self.log.unlink(missing_ok=True)
                self.assertEqual(self.invoke(scenario)["decision"], "block")
                self.assertEqual(self.calls(), [["status", "--json"]])

    def test_failed_start_refuses_with_recovery_guidance_without_delivery(self):
        value = self.invoke("start-failed")
        self.assertEqual(value["decision"], "block")
        self.assertIn("~/.aos/bin/aos start", value["reason"])
        self.assertEqual(self.calls(), [["status", "--json"],
                                      ["--principal", "default", "start"],
                                      ["status", "--json"]])

    def test_duplicate_status_keys_are_refused_without_starting(self):
        self.assertEqual(self.invoke("status-duplicate").get("decision"), "block")
        self.assertEqual(self.calls(), [["status", "--json"]])

    def test_successful_start_without_readiness_never_delivers(self):
        self.assertEqual(self.invoke("start-not-ready")["decision"], "block")
        self.assertEqual(self.calls(), [["status", "--json"],
                                      ["--principal", "default", "start"],
                                      ["status", "--json"]])

    def test_concurrent_start_failure_uses_the_now_running_runtime(self):
        self.assertEqual(self.invoke("concurrent-start"), {})
        self.assertEqual(len(self.calls()), 4)
        self.assertEqual(self.calls()[-1][:3], ["--principal", "claude-code", "hook"])

    def test_hung_start_is_bounded_by_the_existing_binding_deadline(self):
        started = time.monotonic()
        self.assertEqual(self.invoke("start-hung")["decision"], "block")
        self.assertLess(time.monotonic() - started, 12)
        self.assertEqual(len(self.calls()), 2)

    def test_detached_daemon_cannot_hold_the_decision_output_pipe_open(self):
        started = time.monotonic()
        self.assertEqual(self.invoke("detached"), {})
        self.assertLess(time.monotonic() - started, 3)
        self.assertTrue((self.root / "child-pid").exists())

    def test_passive_hook_does_not_start_the_runtime(self):
        self.assertEqual(self.invoke(event="session_start"), {})
        self.assertEqual(len(self.calls()), 1)
        self.assertEqual(self.calls()[0][:3], ["--principal", "claude-code", "hook"])


if __name__ == "__main__":
    unittest.main()
