#!/usr/bin/env python3
"""Exercise Claude and Grok MCP readiness without timing assumptions."""

from __future__ import annotations

import json
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import time


ROOT = Path(__file__).resolve().parent.parent
ORACLE_VERSION = (ROOT / "release/oracle-version").read_text().strip()
HOSTS = {
    "claude": {
        "root_var": "CLAUDE_PLUGIN_ROOT",
        "principal": "claude-code",
        "timeout_key": None,
        "timeout": None,
    },
    "grok": {
        "root_var": "GROK_PLUGIN_ROOT",
        "principal": "grok-code",
        "timeout_key": None,
        "timeout": None,
    },
}


def wait_for(path: Path, process: subprocess.Popen[str], timeout: float = 5.0) -> None:
    deadline = time.monotonic() + timeout
    while not path.exists():
        if process.poll() is not None:
            stdout, stderr = process.communicate()
            raise AssertionError(
                f"MCP launcher exited before readiness marker: {stdout=} {stderr=}"
            )
        if time.monotonic() >= deadline:
            process.kill()
            process.wait()
            raise AssertionError(f"timed out waiting for {path}")
        time.sleep(0.01)


def write_executable(path: Path, body: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body)
    path.chmod(0o700)


def wait_for_log_text(
    directory: Path,
    needle: str,
    processes: tuple[subprocess.Popen[str], ...],
    timeout: float = 5.0,
) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if any(
            needle in path.read_text(errors="replace")
            for path in directory.glob("*")
            if path.is_file()
        ):
            return
        for process in processes:
            if process.poll() is not None:
                stdout, stderr = process.communicate()
                raise AssertionError(
                    f"launcher exited before log marker {needle!r}: {stdout=} {stderr=}"
                )
        time.sleep(0.01)
    raise AssertionError(f"timed out waiting for log marker {needle!r}")


def wait_for_file_count(
    directory: Path,
    count: int,
    process: subprocess.Popen[str],
    timeout: float = 5.0,
) -> None:
    deadline = time.monotonic() + timeout
    while len(list(directory.glob("*"))) < count:
        if process.poll() is not None:
            stdout, stderr = process.communicate()
            raise AssertionError(
                f"launcher exited before {count} arrivals: {stdout=} {stderr=}"
            )
        if time.monotonic() >= deadline:
            process.kill()
            process.wait()
            raise AssertionError(f"timed out waiting for {count} arrivals")
        time.sleep(0.01)


def wait_for_path(path: Path, timeout: float = 5.0) -> None:
    deadline = time.monotonic() + timeout
    while not path.exists():
        if time.monotonic() >= deadline:
            raise AssertionError(f"timed out waiting for {path}")
        time.sleep(0.01)


def launch(
    host: str, workspace: Path, environment: dict[str, str]
) -> subprocess.Popen[str]:
    server = json.loads((ROOT / f"plugins/{host}/.mcp.json").read_text())[
        "mcpServers"
    ]["aos"]
    # Backend installer/identity tests remain direct; the configured adapter
    # is exercised with real MCP messages in test_mcp_setup_status.py.
    command = str(ROOT / f"plugins/{host}/bin/aos-up")
    return subprocess.Popen(
        [command, *server["args"][1:]],
        cwd=workspace,
        env=environment,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )


def assert_success(process: subprocess.Popen[str]) -> None:
    try:
        stdout, stderr = process.communicate(timeout=5)
    except subprocess.TimeoutExpired:
        process.kill()
        stdout, stderr = process.communicate()
        raise AssertionError(f"MCP launcher did not exit: {stdout=} {stderr=}") from None
    assert process.returncode == 0, (process.returncode, stdout, stderr)
    assert stdout == "", stdout
    assert stderr == "", stderr


def exercise_hook_adapter(host: str, root: Path) -> None:
    spec = HOSTS[host]
    test_root = root / f"{host}-hook"
    home = test_root / "home" / ".aos"
    workspace = test_root / "workspace"
    plugin_data = test_root / "plugin-data"
    fake_aos = test_root / "bin" / "aos"
    args_log = test_root / "hook-args"
    token_log = test_root / "hook-tokens"
    payload_log = test_root / "hook-payload"
    hook_cwd = test_root / "hook-cwd"
    workspace.mkdir(parents=True)
    write_executable(
        fake_aos,
        "#!/bin/sh\n"
        "set -eu\n"
        'printf "%s\\n" "$*" >> "$TEST_HOOK_ARGS"\n'
        '[ "$*" != "--principal default start --ephemeral" ] || exit 0\n'
        'if [ "${TEST_HOOK_TRANSPORT_FAILURE:-0}" = 1 ]; then\n'
        '  printf "%s\\n" '
        '"error: daemon transport failed while reading capsule metadata" >&2\n'
        "  exit 93\n"
        "fi\n"
        'case "$1" in --principal) '
        'pwd -P > "$TEST_HOOK_CWD"; '
        'printf "%s\\n" "${ASTRID_HOOK_TOKEN:-}" >> "$TEST_HOOK_TOKENS" ;; esac\n'
        'cat > "$TEST_HOOK_PAYLOAD"\n'
        'case "$AOS_HOST" in grok) printf "%s\\n" "{}" ;; *) '
        'printf "%s\\n" \'{"hookSpecificOutput":{"hookEventName":"UserPromptSubmit",'
        '"additionalContext":"private same-turn context"}}\' ;; esac\n',
    )
    environment = {
        "HOME": str(test_root / "home"),
        "AOS_HOME": str(home),
        "AOS_BIN": str(fake_aos),
        "AOS_HOST": host,
        "AOS_PLUGIN_ROOT": str(ROOT / f"plugins/{host}"),
        str(spec["root_var"]): str(ROOT / f"plugins/{host}"),
        "PLUGIN_DATA": str(plugin_data),
        "ASTRID_PRINCIPAL_ID": str(spec["principal"]),
        "ASTRID_HOST_HOOK_FAIL_CLOSED": "1",
        "PATH": "/usr/bin:/bin",
        "TEST_HOOK_ARGS": str(args_log),
        "TEST_HOOK_TOKENS": str(token_log),
        "TEST_HOOK_PAYLOAD": str(payload_log),
        "TEST_HOOK_CWD": str(hook_cwd),
        "TMPDIR": str(test_root),
    }
    payload = json.dumps(
        {"session_id": "hook-session", "turn_id": "turn-one", "prompt": "hello"}
    )
    command = [str(ROOT / f"plugins/{host}/bin/aos-up"), "hook", "user_prompt_submit"]
    for _ in range(2):
        result = subprocess.run(
            command,
            cwd=workspace,
            env=environment,
            input=payload,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=5,
            check=False,
        )
        assert result.returncode == 0, (result.returncode, result.stdout, result.stderr)
        assert result.stderr == "", result.stderr
        hook_output = json.loads(result.stdout)
        assert hook_output == ({} if host == "grok" else {"hookSpecificOutput": {
            "hookEventName": "UserPromptSubmit",
            "additionalContext": "private same-turn context",
        }})

    invocations = args_log.read_text().splitlines()
    hook_invocations = [
        line for line in invocations if line.startswith("--principal") and " hook " in line
    ]
    # Native hooks use the CLI's bounded registry query, not a second metadata
    # subprocess or a daemon bootstrap inside the host's blocking hook.
    assert len(invocations) == 2 and len(hook_invocations) == 2, invocations
    assert all(invocation.endswith("--format json") for invocation in invocations)
    expected = (
        f"--principal {spec['principal']} hook --host {host} "
        f"--session {host}-{hashlib.sha256(b'hook-session').hexdigest()} "
        "--event user_prompt_submit --workspace cwd-"
    )
    assert all(
        invocation.startswith(expected) for invocation in hook_invocations
    ), hook_invocations
    assert all(" emit " not in f" {invocation} " for invocation in invocations)
    tokens = token_log.read_text().splitlines()
    assert len(tokens) == 2 and tokens[0] == tokens[1], tokens
    assert 32 <= len(tokens[0]) <= 128 and tokens[0].isalnum(), tokens[0]
    assert json.loads(payload_log.read_text()) == json.loads(payload)

    wrong_principal = "wrong-code"
    principal_environment = dict(environment)
    principal_environment["ASTRID_PRINCIPAL_ID"] = wrong_principal
    principal_environment["TEST_HOOK_ARGS"] = str(args_log) + ".principal"
    result = subprocess.run(
        command,
        cwd=workspace,
        env=principal_environment,
        input=payload,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=5,
        check=False,
    )
    assert result.returncode != 0, (result.stdout, result.stderr)
    assert f"refusing non-{spec['principal']} principal" in result.stderr
    assert not Path(str(args_log) + ".principal").exists()

    transport_environment = dict(environment)
    transport_plugin_data = test_root / "plugin-data-transport"
    transport_environment["PLUGIN_DATA"] = str(transport_plugin_data)
    transport_environment["TEST_HOOK_TRANSPORT_FAILURE"] = "1"
    transport_environment["TEST_HOOK_ARGS"] = str(args_log) + ".transport"
    transport_environment["TEST_HOOK_CWD"] = str(hook_cwd) + ".transport"
    transport = subprocess.run(
        command,
        cwd=workspace,
        env=transport_environment,
        input=payload,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=5,
        check=False,
    )
    assert transport.returncode == 1, (transport.stdout, transport.stderr)
    assert "AOS rejected" in transport.stderr
    failed_calls = Path(transport_environment["TEST_HOOK_ARGS"]).read_text().splitlines()
    assert len(failed_calls) == 1 and " hook " in failed_calls[0], failed_calls
    assert not Path(transport_environment["TEST_HOOK_CWD"]).exists()
    assert not (home / "cache").exists()


def exercise_prebootstrap_invalid_principal(host: str, root: Path) -> None:
    spec = HOSTS[host]
    test_root = root / f"{host}-prebootstrap-principal"
    home = test_root / "home" / ".aos"
    workspace = test_root / "workspace"
    fake_aos = test_root / "bin" / "aos"
    fake_installer = test_root / "fake-installer"
    aos_args = test_root / "aos-args"
    installer_args = test_root / "installer-args"
    workspace.mkdir(parents=True)
    write_executable(
        fake_aos,
        "#!/bin/sh\n"
        'printf "%s\\n" "$*" >> "$TEST_AOS_ARGS"\n'
        "exit 0\n",
    )
    write_executable(
        fake_installer,
        "#!/bin/sh\n"
        'printf "%s\\n" "$*" >> "$TEST_INSTALLER_ARGS"\n'
        "exit 1\n",
    )
    environment = {
        "HOME": str(test_root / "home"),
        "AOS_BIN": str(fake_aos),
        "AOS_HOME": str(home),
        "AOS_HOST": host,
        "AOS_ORACLES_INSTALLER": str(fake_installer),
        "AOS_PLUGIN_ROOT": str(ROOT / f"plugins/{host}"),
        str(HOSTS[host]["root_var"]): str(ROOT / f"plugins/{host}"),
        "PATH": "/usr/bin:/bin",
        "TMPDIR": str(test_root),
        "TEST_AOS_ARGS": str(aos_args),
        "TEST_INSTALLER_ARGS": str(installer_args),
    }
    cases = (
        (["--help", "--", "--foo"], "-- --foo"),
        (["--", "--", "--help"], "-- --help"),
        (["--first", "--principal", "foreign"], "principal foreign"),
        (["--help", "--principal=foreign"], "principal=foreign"),
        (["--", "--principal", "foreign"], "principal foreign"),
        (["--", "--principal=foreign"], "principal=foreign"),
    )
    for arguments, needle in cases:
        result = subprocess.run(
            [str(ROOT / f"plugins/{host}/bin/aos-up"), *arguments],
            cwd=workspace,
            env=environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=5,
            check=False,
        )
        assert result.returncode != 0, (arguments, result.stdout, result.stderr)
        if "--principal" in arguments or "--principal=foreign" in arguments:
            assert f"refusing non-{spec['principal']} principal" in result.stderr, (
                arguments,
                result.stderr,
            )
        else:
            assert (
                "user end-of-options markers are not supported after the first argument"
                in result.stderr
            ), (arguments, result.stderr)
            assert needle in " ".join(arguments)
        assert not aos_args.exists(), arguments
        assert not installer_args.exists(), arguments
    assert not home.exists(), arguments
    assert not (home / "runtime").exists(), arguments
    assert not (home / "cache").exists(), arguments

    for principal_variable, expected_ambient in (
        ("ASTRID_PRINCIPAL_ID", "foreign-principal"),
        ("AOS_PRINCIPAL_ID", "foreign-principal"),
    ):
        conflict_environment = dict(environment)
        conflict_environment[principal_variable] = expected_ambient
        conflict = subprocess.run(
            [str(ROOT / f"plugins/{host}/bin/aos-up"), "--principal", spec["principal"]],
            cwd=workspace,
            env=conflict_environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=5,
            check=False,
        )
        assert conflict.returncode != 0, (principal_variable, conflict.stdout, conflict.stderr)
        assert f"refusing non-{spec['principal']} principal" in conflict.stderr
        assert not aos_args.exists(), principal_variable
        assert not installer_args.exists(), principal_variable

    placeholder = "${user_config.principal}"
    masked_conflicts = (
        {"ASTRID_PRINCIPAL_ID": placeholder, "AOS_PRINCIPAL_ID": "foreign-principal"},
        {"ASTRID_PRINCIPAL_ID": "foreign-principal", "AOS_PRINCIPAL_ID": placeholder},
    )
    for masked_conflict in masked_conflicts:
        conflict_environment = dict(environment)
        conflict_environment.update(masked_conflict)
        conflict = subprocess.run(
            [str(ROOT / f"plugins/{host}/bin/aos-up"), "--principal", spec["principal"]],
            cwd=workspace,
            env=conflict_environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=5,
            check=False,
        )
        assert conflict.returncode != 0, (masked_conflict, conflict.stdout, conflict.stderr)
        assert f"refusing non-{spec['principal']} principal" in conflict.stderr
        assert not aos_args.exists(), masked_conflict
        assert not installer_args.exists(), masked_conflict

    # The doctor honors the same ambient principal boundary before it can touch
    # the product workspace or provisioning path.
    for principal_variable in ("ASTRID_PRINCIPAL_ID", "AOS_PRINCIPAL_ID"):
        doctor_environment = dict(environment)
        doctor_environment[principal_variable] = "foreign-principal"
        doctor = subprocess.run(
            [str(ROOT / f"plugins/{host}/bin/aos-doctor"), "--format", "hook"],
            cwd=workspace,
            env=doctor_environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=5,
            check=False,
        )
        assert doctor.returncode != 0, (principal_variable, doctor.stderr)
        assert f"refusing non-{spec['principal']} principal" in doctor.stderr
        assert not aos_args.exists(), principal_variable
        assert not installer_args.exists(), principal_variable
        assert not home.exists(), principal_variable

    for masked_conflict in masked_conflicts:
        doctor_environment = dict(environment)
        doctor_environment.update(masked_conflict)
        doctor = subprocess.run(
            [str(ROOT / f"plugins/{host}/bin/aos-doctor"), "--format", "hook"],
            cwd=workspace,
            env=doctor_environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=5,
            check=False,
        )
        assert doctor.returncode != 0, (masked_conflict, doctor.stdout, doctor.stderr)
        assert f"refusing non-{spec['principal']} principal" in doctor.stderr
        assert not aos_args.exists(), masked_conflict
        assert not installer_args.exists(), masked_conflict
        assert not home.exists(), masked_conflict


def exercise_host_plugin_identity(host: str, root: Path) -> None:
    test_root = root / f"{host}-plugin-identity"
    home = test_root / "home" / ".aos"
    workspace = test_root / "workspace"
    fake_aos = test_root / "bin" / "aos"
    fake_installer = test_root / "fake-installer"
    aos_args = test_root / "aos-args"
    installer_args = test_root / "installer-args"
    workspace.mkdir(parents=True)
    write_executable(
        fake_aos,
        "#!/bin/sh\n"
        'printf "%s\\n" "$*" >> "$TEST_AOS_ARGS"\n'
        "exit 0\n",
    )
    write_executable(
        fake_installer,
        "#!/bin/sh\n"
        'printf "%s\\n" "$*" >> "$TEST_INSTALLER_ARGS"\n'
        "exit 1\n",
    )

    other_host = "grok" if host == "claude" else "claude"
    mismatched_root = test_root / f"regular-{other_host}-root"
    mismatched_marker = mismatched_root / f".{other_host}-plugin/plugin.json"
    mismatched_marker.parent.mkdir(parents=True)
    mismatched_marker.write_text("{}\n")

    symlinked_root = test_root / "symlinked-root"
    actual_marker = test_root / "actual-plugin.json"
    symlinked_marker = symlinked_root / f".{host}-plugin/plugin.json"
    symlinked_marker.parent.mkdir(parents=True)
    actual_marker.write_text("{}\n")
    symlinked_marker.symlink_to(actual_marker)

    nonregular_root = test_root / "nonregular-root"
    nonregular_marker = nonregular_root / f".{host}-plugin/plugin.json"
    nonregular_marker.parent.mkdir(parents=True)
    os.mkfifo(nonregular_marker)

    missing_root = test_root / "missing-root"
    missing_root.mkdir()
    common_launcher = ROOT / "plugins/common/bin/aos-up"
    vendored_launcher = ROOT / f"plugins/{host}/bin/aos-up"
    cases = (
        ("missing common", missing_root, common_launcher),
        ("missing vendored", missing_root, vendored_launcher),
        ("mismatched", mismatched_root, common_launcher),
        ("symlinked", symlinked_root, common_launcher),
        ("non-regular", nonregular_root, vendored_launcher),
    )
    for label, plugin_root, launcher in cases:
        environment = {
            "HOME": str(test_root / "home"),
            "AOS_BIN": str(fake_aos),
            "AOS_HOME": str(home),
            "AOS_HOST": host,
            "AOS_ORACLES_INSTALLER": str(fake_installer),
            "AOS_PLUGIN_ROOT": str(plugin_root),
            str(HOSTS[host]["root_var"]): str(plugin_root),
            "PATH": "/usr/bin:/bin",
            "TMPDIR": str(test_root),
            "TEST_AOS_ARGS": str(aos_args),
            "TEST_INSTALLER_ARGS": str(installer_args),
        }
        result = subprocess.run(
            [str(launcher), "--help"],
            cwd=workspace,
            env=environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=5,
            check=False,
        )
        assert result.returncode == 2, (label, result.stdout, result.stderr)
        assert f"plugin identity is not {host}" in result.stderr, (label, result.stderr)
        assert result.stdout == "", (label, result.stdout)
        assert not aos_args.exists(), label
        assert not installer_args.exists(), label
        assert not home.exists(), label
        assert not (home / "extensions/oracles").exists(), label


def exercise_doctor_rejects_unknown_host(host: str, root: Path) -> None:
    test_root = root / f"{host}-doctor-unknown-host"
    home = test_root / "home" / ".aos"
    workspace = test_root / "workspace"
    fake_aos = test_root / "bin" / "aos"
    fake_installer = test_root / "fake-installer"
    aos_args = test_root / "aos-args"
    installer_args = test_root / "installer-args"
    workspace.mkdir(parents=True)
    write_executable(
        fake_aos,
        "#!/bin/sh\n"
        'printf "%s\\n" "$*" >> "$TEST_AOS_ARGS"\n'
        "exit 0\n",
    )
    write_executable(
        fake_installer,
        "#!/bin/sh\n"
        'printf "%s\\n" "$*" >> "$TEST_INSTALLER_ARGS"\n'
        "exit 1\n",
    )
    environment = {
        "HOME": str(test_root / "home"),
        "AOS_BIN": str(fake_aos),
        "AOS_HOME": str(home),
        "AOS_HOST": host,
        "AOS_ORACLES_INSTALLER": str(fake_installer),
        "AOS_PLUGIN_ROOT": str(ROOT / f"plugins/{host}"),
        "PATH": "/usr/bin:/bin",
        "TEST_AOS_ARGS": str(aos_args),
        "TEST_INSTALLER_ARGS": str(installer_args),
    }
    for bad_host in ("codex", "evil"):
        result = subprocess.run(
            [str(ROOT / f"plugins/{host}/bin/aos-doctor"), "--format", "hook"],
            cwd=workspace,
            env={**environment, "AOS_HOST": bad_host},
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=5,
            check=False,
        )
        assert result.returncode == 2, (bad_host, result.stdout, result.stderr)
        assert f"unsupported host '{bad_host}'; want claude or grok" in result.stderr
        assert result.stdout == "", result.stdout
        assert not aos_args.exists(), bad_host
        assert not installer_args.exists(), bad_host
        assert not home.exists(), bad_host

    other_host = "grok" if host == "claude" else "claude"
    mismatch = subprocess.run(
        [str(ROOT / f"plugins/{host}/bin/aos-doctor"), "--format", "hook"],
        cwd=workspace,
        env={**environment, "AOS_HOST": other_host},
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=5,
        check=False,
    )
    assert mismatch.returncode == 2, (mismatch.stdout, mismatch.stderr)
    assert f"plugin identity is not {other_host}" in mismatch.stderr
    assert not aos_args.exists(), other_host
    assert not installer_args.exists(), other_host


def exercise_default_host_without_injection(host: str, root: Path) -> None:
    test_root = root / f"{host}-default-host"
    test_root.mkdir()
    installer = test_root / "missing-installer"
    installer_args = test_root / "installer-args"
    write_executable(installer, '#!/bin/sh\nprintf "%s\\n" "$*" > "$TEST_INSTALLER_ARGS"\nexit 77\n')
    environment = {
        "HOME": str(test_root / "home"),
        "AOS_HOME": str(test_root / "home/.aos"),
        # Grok's Claude-compatible loader also uses CLAUDE_PLUGIN_ROOT.
        # The packaged marker must identify the host without host injection.
        "CLAUDE_PLUGIN_ROOT": str(ROOT / f"plugins/{host}"),
        "AOS_ORACLES_INSTALLER": str(installer),
        "TEST_INSTALLER_ARGS": str(installer_args),
        "PATH": "/usr/bin:/bin",
    }
    result = subprocess.run(
        [str(ROOT / f"plugins/{host}/bin/aos-up"), "--principal", HOSTS[host]["principal"], "--help"],
        cwd=test_root,
        env=environment,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=5,
        check=False,
    )
    assert result.returncode == 1, (result.returncode, result.stdout, result.stderr)
    assert f"automatic {host} provisioning failed" in result.stderr
    assert f"--host {host}" in installer_args.read_text()
    installer_args.unlink()
    doctor = subprocess.run(
        [str(ROOT / f"plugins/{host}/bin/aos-doctor"), "--format", "hook"],
        cwd=test_root, env=environment, text=True,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5, check=False,
    )
    assert doctor.returncode == 0, (doctor.stdout, doctor.stderr)
    assert f"--host {host}" in installer_args.read_text()


def exercise_transport_failure(host: str, root: Path) -> None:
    spec = HOSTS[host]
    test_root = root / f"{host}-capsule-transport"
    home = test_root / "home" / ".aos"
    workspace = test_root / "user-project"
    fake_installer = test_root / "fake-installer"
    aos_args = test_root / "aos-args"
    installer_args = test_root / "installer-args"
    workspace.mkdir(parents=True)
    (home / "bin").mkdir(parents=True)
    write_executable(
        fake_installer,
        "#!/bin/sh\n"
        'printf "%s\\n" "$*" >> "$TEST_INSTALLER_ARGS"\n'
        "exit 1\n",
    )
    write_executable(
        home / "bin/aos",
        "#!/bin/sh\n"
        'printf "%s\\n" "$*" >> "$TEST_AOS_ARGS"\n'
        'case " ${*:-} " in\n'
        '  *" capsule show aos-mcp "*)\n'
        '    printf "%s\\n" '
        '"error: daemon transport failed while reading capsule metadata" >&2\n'
        "    exit 93\n"
        "    ;;\n"
        "esac\n",
    )
    environment = {
        "HOME": str(test_root / "home"),
        "AOS_BIN": str(home / "bin/aos"),
        "AOS_HOME": str(home),
        "AOS_HOST": host,
        "AOS_ORACLES_INSTALLER": str(fake_installer),
        "AOS_PLUGIN_ROOT": str(ROOT / f"plugins/{host}"),
        str(spec["root_var"]): str(ROOT / f"plugins/{host}"),
        "PATH": "/usr/bin:/bin",
        "TEST_AOS_ARGS": str(aos_args),
        "TEST_INSTALLER_ARGS": str(installer_args),
    }
    launcher = subprocess.run(
        [str(ROOT / f"plugins/{host}/bin/aos-up")],
        cwd=workspace,
        env=environment,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=5,
        check=False,
    )
    assert launcher.returncode == 93, (launcher.returncode, launcher.stderr)
    assert "daemon transport failed while reading capsule metadata" in launcher.stderr
    doctor = subprocess.run(
        [str(ROOT / f"plugins/{host}/bin/aos-doctor"), "--format", "hook"],
        cwd=workspace,
        env=environment,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=5,
        check=False,
    )
    assert doctor.returncode == 93, (doctor.returncode, doctor.stderr)
    assert "daemon transport failed while reading capsule metadata" in doctor.stderr
    assert not installer_args.exists()
    assert not (home / f"extensions/oracles/{host}/Pack.lock").exists()
    assert not (home / "runtime").exists()
    assert not (home / "cache").exists()


def exercise_host(host: str, root: Path) -> None:
    spec = HOSTS[host]
    server = json.loads((ROOT / f"plugins/{host}/.mcp.json").read_text())[
        "mcpServers"
    ]["aos"]
    if spec["timeout_key"] is not None:
        assert server[spec["timeout_key"]] == spec["timeout"]
    else:
        assert "timeout" not in server
        assert "startup_timeout_sec" not in server
    assert "cwd" not in server

    home = root / host / "home" / ".aos"
    workspace = root / host / "user-project"
    fake_bin = root / host / "fake-bin"
    wait_marker = root / host / "wait-observed"
    wait_gate = root / host / "release-waiter"
    fake_installer = root / host / "waiting-installer"
    cwd_log = root / host / "aos-cwd"
    args_log = root / host / "aos-args"
    workspace.mkdir(parents=True)
    fake_bin.mkdir()

    write_executable(
        fake_bin / "sleep",
        "#!/bin/sh\n"
        ': > "$TEST_WAIT_MARKER"\n'
        'while [ ! -e "$TEST_WAIT_GATE" ]; do /bin/sleep 0.01; done\n',
    )
    # This fixture supplies readiness externally. Never download a public
    # installer while testing its deterministic wait gate (slow GitHub I/O
    # otherwise outlives the five-second assertion on hosted Linux).
    write_executable(
        fake_installer,
        '#!/bin/sh\nwhile [ ! -e "$TEST_WAIT_GATE" ]; do /bin/sleep 0.01; done\n',
    )
    environment = {
        "HOME": str(root / host / "home"),
        "AOS_HOME": str(home),
        "AOS_HOST": host,
        str(spec["root_var"]): str(ROOT / f"plugins/{host}"),
        "PATH": f"{fake_bin}:/usr/bin:/bin",
        "TEST_WAIT_MARKER": str(wait_marker),
        "TEST_WAIT_GATE": str(wait_gate),
        "AOS_ORACLES_INSTALLER": str(fake_installer),
        "TEST_AOS_CWD": str(cwd_log),
        "TEST_AOS_ARGS": str(args_log),
    }

    # Model a SessionStart installer already holding the shared lock. These
    # cases control each half of readiness independently; launcher-owned
    # bootstrap is exercised separately below.
    active_lock = home / "extensions/oracles/.install.lock"
    active_lock.parent.mkdir(parents=True)
    active_lock.write_text(f"{os.getpid()}\n")

    write_executable(
        home / "bin/aos",
        "#!/bin/sh\n"
        'pwd -P > "$TEST_AOS_CWD"\n'
        'printf "%s\\n" "$*" > "$TEST_AOS_ARGS"\n',
    )

    # The executable alone is not a committed host installation.
    process = launch(host, workspace, environment)
    wait_for(wait_marker, process)
    receipt = home / f"extensions/oracles/{host}/Pack.lock"
    receipt.parent.mkdir(parents=True)
    receipt.write_text(f'version = "{ORACLE_VERSION}"\n')
    wait_gate.touch()
    assert_success(process)

    assert Path(cwd_log.read_text().strip()) == (home / "runtime").resolve()
    assert args_log.read_text().strip() == (
        f"--principal {spec['principal']} mcp serve"
    )

    args_before = args_log.read_text()
    for bad_environment, bad_arguments in (
        ({**environment, "ASTRID_PRINCIPAL_ID": "wrong-code"}, []),
        (environment, ["--principal", "wrong-code"]),
        (environment, ["--principal=wrong-code"]),
    ):
        rejected = subprocess.run(
            [str(ROOT / f"plugins/{host}/bin/aos-up"), *bad_arguments],
            cwd=workspace,
            env=bad_environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=5,
            check=False,
        )
        assert rejected.returncode != 0, (rejected.stdout, rejected.stderr)
        assert (
            f"refusing non-{spec['principal']} principal on the {host} plugin path"
            in rejected.stderr
        )
    added_arguments = args_log.read_text()[len(args_before):].splitlines()
    assert not any(argument.endswith(" mcp serve") for argument in added_arguments)

    # A user end-of-options marker is parsed out and never reaches AOS argv.
    user_marker = subprocess.run(
        [str(ROOT / f"plugins/{host}/bin/aos-up"), "--", "--help"],
        cwd=workspace,
        env=environment,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=5,
        check=False,
    )
    assert user_marker.returncode == 0, (user_marker.stdout, user_marker.stderr)
    assert args_log.read_text().splitlines()[-1] == (
        f"--principal {spec['principal']} mcp serve --help"
    )

    args_before_markers = args_log.read_text()
    for marker_arguments in (
        ["--", "--", "--help"],
        ["--help", "--", "--foo"],
    ):
        marker = subprocess.run(
            [str(ROOT / f"plugins/{host}/bin/aos-up"), *marker_arguments],
            cwd=workspace,
            env=environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=5,
            check=False,
        )
        assert marker.returncode != 0, (marker_arguments, marker.stdout, marker.stderr)
        assert (
            "user end-of-options markers are not supported after the first argument"
            in marker.stderr
        )
    assert args_log.read_text() == args_before_markers

    # A receipt alone is not ready until the product command is executable.
    (home / "bin/aos").unlink()
    wait_marker.unlink()
    wait_gate.unlink()
    process = launch(host, workspace, environment)
    wait_for(wait_marker, process)
    write_executable(
        home / "bin/aos",
        "#!/bin/sh\n"
        'pwd -P > "$TEST_AOS_CWD"\n'
        'printf "%s\\n" "$*" > "$TEST_AOS_ARGS"\n',
    )
    wait_gate.touch()
    assert_success(process)

    # A ready host never enters the polling path.
    wait_marker.unlink()
    wait_gate.unlink()
    process = launch(host, workspace, environment)
    assert_success(process)
    assert not wait_marker.exists()


def exercise_blank_slate_bootstrap(host: str, root: Path) -> None:
    spec = HOSTS[host]
    home = root / f"{host}-bootstrap" / "home" / ".aos"
    workspace = root / f"{host}-bootstrap" / "user-project"
    installer_log = root / f"{host}-bootstrap" / "installer-args"
    cwd_log = root / f"{host}-bootstrap" / "aos-cwd"
    args_log = root / f"{host}-bootstrap" / "aos-args"
    fake_installer = root / f"{host}-bootstrap" / "fake-installer"
    workspace.mkdir(parents=True)

    write_executable(
        fake_installer,
        "#!/bin/sh\n"
        "set -eu\n"
        'printf "%s\\n" "$*" > "$TEST_INSTALL_LOG"\n'
        'host=""\n'
        'while [ "$#" -gt 0 ]; do\n'
        '  case "$1" in --host) shift; host=${1:-} ;; esac\n'
        '  shift\n'
        'done\n'
        '[ "$host" = "$TEST_EXPECTED_HOST" ]\n'
        'mkdir -p "$AOS_HOME/bin" "$AOS_HOME/extensions/oracles/$host"\n'
        'rm -f "$AOS_HOME/runtime/preflight-started"\n'
        f'printf "%s\\n" \'version = "{ORACLE_VERSION}"\' > "$AOS_HOME/extensions/oracles/$host/Pack.lock"\n'
        'cat > "$AOS_HOME/bin/aos" <<\'AOS\'\n'
        "#!/bin/sh\n"
        'pwd -P > "$TEST_AOS_CWD"\n'
        'printf "%s\\n" "$*" > "$TEST_AOS_ARGS"\n'
        'case " $* " in\n'
        '  *" start --ephemeral "*) touch "$AOS_HOME/runtime/preflight-started"; exit 0 ;;\n'
        '  *" capsule show "*) [ -f "$AOS_HOME/runtime/preflight-started" ] || exit 94 ;;\n'
        'esac\n'
        "AOS\n"
        'chmod 700 "$AOS_HOME/bin/aos"\n',
    )

    environment = {
        "HOME": str(root / f"{host}-bootstrap" / "home"),
        "AOS_HOME": str(home),
        "AOS_HOST": host,
        str(spec["root_var"]): str(ROOT / f"plugins/{host}"),
        "AOS_ORACLES_INSTALLER": str(fake_installer),
        "PATH": "/usr/bin:/bin",
        "TEST_EXPECTED_HOST": host,
        "TEST_INSTALL_LOG": str(installer_log),
        "TEST_AOS_CWD": str(cwd_log),
        "TEST_AOS_ARGS": str(args_log),
    }

    (home / "runtime").mkdir(parents=True)
    write_executable(
        home / "bin/aos",
        '#!/bin/sh\n'
        'case " $* " in\n'
        '  *" start --ephemeral "*) touch "$AOS_HOME/runtime/preflight-started"; exit 0 ;;\n'
        '  *) printf "%s\\n" "capsule \'aos-mcp\' is not installed for agent \'$AOS_HOST-code\'"; exit 1 ;;\n'
        'esac\n',
    )
    process = launch(host, workspace, environment)
    assert_success(process)
    invocation = installer_log.read_text().strip()
    assert f"--host {host}" in invocation
    assert "--skip-host-plugin" in invocation
    assert "--yes" in invocation
    assert f"--oracle-version {ORACLE_VERSION}" in invocation
    assert "--claude-auth" not in invocation
    assert "--claude-mode" not in invocation

    for other_host in HOSTS:
        receipt = home / f"extensions/oracles/{other_host}/Pack.lock"
        assert receipt.exists() == (other_host == host), receipt
    assert Path(cwd_log.read_text().strip()) == (home / "runtime").resolve()
    assert args_log.read_text().strip() == (
        f"--principal {spec['principal']} mcp serve"
    )


def exercise_doctor_waits_for_concurrent_bootstrap(host: str, root: Path) -> None:
    spec = HOSTS[host]
    test_root = root / f"{host}-doctor-race"
    home = test_root / "home" / ".aos"
    fake_bin = test_root / "fake-bin"
    wait_marker = test_root / "wait-observed"
    wait_gate = test_root / "release-waiter"
    fake_installer = test_root / "active-installer"
    attempts = test_root / "installer-attempts"
    fake_bin.mkdir(parents=True)

    write_executable(
        fake_bin / "sleep",
        "#!/bin/sh\n"
        ': > "$TEST_WAIT_MARKER"\n'
        'while [ ! -e "$TEST_WAIT_GATE" ]; do /bin/sleep 0.01; done\n',
    )
    write_executable(
        fake_installer,
        "#!/bin/sh\n"
        "set -eu\n"
        'printf "%s\\n" attempt >> "$TEST_INSTALL_ATTEMPTS"\n'
        'lock="$AOS_HOME/extensions/oracles/.install.lock"\n'
        'if [ -f "$lock" ]; then\n'
        '  printf "%s\\n" "aos-oracles: another oracle installation is active for $AOS_HOME" >&2\n'
        "  exit 1\n"
        "fi\n"
        'host="$TEST_EXPECTED_HOST"\n'
        'mkdir -p "$AOS_HOME/bin" "$AOS_HOME/extensions/oracles/$host"\n'
        f'printf "%s\\n" \'version = "{ORACLE_VERSION}"\' > "$AOS_HOME/extensions/oracles/$host/Pack.lock"\n'
        'cat > "$AOS_HOME/bin/aos" <<\'AOS\'\n'
        "#!/bin/sh\n"
        'case " ${*:-} " in\n'
        '  *" --version "*) printf "%s\\n" "Unicity AOS 2026.1.0" ;;\n'
        '  *" capsule show aos-mcp "*) exit 0 ;;\n'
        '  *" status --json "*) printf "%s\\n" \'{"state":"running"}\' ;;\n'
        '  *" update --check "*) exit 0 ;;\n'
        '  *) exit 0 ;;\n'
        "esac\n"
        "AOS\n"
        'chmod 700 "$AOS_HOME/bin/aos"\n',
    )

    # Another host owns the shared installer lock. Completing that install does
    # not create this host's receipt, so the doctor must retry its own installer.
    active_lock = home / "extensions/oracles/.install.lock"
    active_lock.parent.mkdir(parents=True)
    active_lock.write_text(f"{os.getpid()}\n")

    environment = {
        "HOME": str(test_root / "home"),
        "AOS_HOME": str(home),
        "AOS_HOST": host,
        str(spec["root_var"]): str(ROOT / f"plugins/{host}"),
        "AOS_ORACLES_INSTALLER": str(fake_installer),
        "PATH": f"{fake_bin}:/usr/bin:/bin",
        "TMPDIR": str(test_root),
        "TEST_WAIT_MARKER": str(wait_marker),
        "TEST_WAIT_GATE": str(wait_gate),
        "TEST_INSTALL_ATTEMPTS": str(attempts),
        "TEST_EXPECTED_HOST": host,
    }
    doctor = subprocess.Popen(
        [str(ROOT / f"plugins/{host}/bin/aos-doctor"), "--format", "hook"],
        cwd=test_root,
        env=environment,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    wait_for(wait_marker, doctor)
    active_lock.unlink()
    wait_gate.touch()
    stdout, stderr = doctor.communicate(timeout=5)
    assert doctor.returncode == 0, (doctor.returncode, stdout, stderr)
    assert stderr == "", stderr
    context = json.loads(stdout)["hookSpecificOutput"]["additionalContext"]
    assert "governed oracle session ready" in context
    assert str(spec["principal"]) in context
    assert "Workspace and principal-home Skills can extend this host" in context
    assert "list_skills" in context
    assert "read_skill" in context
    attempt_count = len(attempts.read_text().splitlines())
    assert attempt_count in (1, 2), attempt_count


def exercise_abandoned_lock_recovery(
    host: str, root: Path, actor: str
) -> None:
    spec = HOSTS[host]
    test_root = root / f"{host}-{actor}-abandoned-lock"
    home = test_root / "home" / ".aos"
    workspace = test_root / "user-project"
    fake_bin = test_root / "fake-bin"
    fake_installer = test_root / "contended-installer"
    wait_marker = test_root / "wait-observed"
    wait_gate = test_root / "release-waiter"
    attempts = test_root / "installer-attempts"
    args_log = test_root / "aos-args"
    workspace.mkdir(parents=True)
    fake_bin.mkdir()
    stale_lock = home / "extensions/oracles/.install.lock"
    stale_lock.parent.mkdir(parents=True)

    lock_owner = subprocess.Popen(["/bin/sleep", "60"])
    stale_lock.write_text(f"{lock_owner.pid}\n")

    write_executable(
        fake_bin / "sleep",
        "#!/bin/sh\n"
        ': > "$TEST_WAIT_MARKER"\n'
        'while [ ! -e "$TEST_WAIT_GATE" ]; do /bin/sleep 0.01; done\n',
    )

    write_executable(
        fake_installer,
        "#!/bin/sh\n"
        "set -eu\n"
        'printf "%s\\n" attempt >> "$TEST_INSTALL_ATTEMPTS"\n'
        'lock="$AOS_HOME/extensions/oracles/.install.lock"\n'
        'if [ -f "$lock" ]; then\n'
        '  owner=$(cat "$lock")\n'
        '  if kill -0 "$owner" 2>/dev/null; then\n'
        '    printf "%s\\n" "aos-oracles: another oracle installation is active for $AOS_HOME" >&2\n'
        "    exit 1\n"
        "  fi\n"
        '  rm -f "$lock"\n'
        "fi\n"
        'host="$TEST_EXPECTED_HOST"\n'
        'mkdir -p "$AOS_HOME/bin" "$AOS_HOME/extensions/oracles/$host"\n'
        f'printf "%s\\n" \'version = "{ORACLE_VERSION}"\' > "$AOS_HOME/extensions/oracles/$host/Pack.lock"\n'
        'cat > "$AOS_HOME/bin/aos" <<\'AOS\'\n'
        "#!/bin/sh\n"
        'printf "%s\\n" "$*" >> "$TEST_AOS_ARGS"\n'
        'case " ${*:-} " in\n'
        '  *" --version "*) printf "%s\\n" "Unicity AOS 2026.1.0" ;;\n'
        '  *" capsule show aos-mcp "*) exit 0 ;;\n'
        '  *" status --json "*) printf "%s\\n" \'{"state":"running"}\' ;;\n'
        '  *" update --check "*) exit 0 ;;\n'
        '  *) exit 0 ;;\n'
        "esac\n"
        "AOS\n"
        'chmod 700 "$AOS_HOME/bin/aos"\n',
    )
    environment = {
        "HOME": str(test_root / "home"),
        "AOS_HOME": str(home),
        "AOS_HOST": host,
        str(spec["root_var"]): str(ROOT / f"plugins/{host}"),
        "AOS_ORACLES_INSTALLER": str(fake_installer),
        "PATH": f"{fake_bin}:/usr/bin:/bin",
        "TMPDIR": str(test_root),
        "TEST_EXPECTED_HOST": host,
        "TEST_INSTALL_ATTEMPTS": str(attempts),
        "TEST_WAIT_MARKER": str(wait_marker),
        "TEST_WAIT_GATE": str(wait_gate),
        "TEST_AOS_ARGS": str(args_log),
    }

    if actor == "launcher":
        process = launch(host, workspace, environment)
    else:
        process = subprocess.Popen(
            [str(ROOT / f"plugins/{host}/bin/aos-doctor"), "--format", "hook"],
            cwd=workspace,
            env=environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )

    try:
        wait_for(wait_marker, process)
        lock_owner.terminate()
        lock_owner.wait(timeout=5)
        wait_gate.touch()
        if actor == "launcher":
            assert_success(process)
            assert [
                line
                for line in args_log.read_text().splitlines()
                if line.endswith(" mcp serve")
            ] == [
                f"--principal {spec['principal']} mcp serve"
            ]
        else:
            stdout, stderr = process.communicate(timeout=5)
            assert process.returncode == 0, (process.returncode, stdout, stderr)
            assert stderr == "", stderr
            context = json.loads(stdout)["hookSpecificOutput"]["additionalContext"]
            assert "governed oracle session ready" in context
            assert "Workspace and principal-home Skills can extend this host" in context
    finally:
        if lock_owner.poll() is None:
            lock_owner.terminate()
            lock_owner.wait(timeout=5)
    recorded_attempts = attempts.read_text().splitlines()
    assert recorded_attempts
    assert set(recorded_attempts) == {"attempt"}
    assert not stale_lock.exists()
    assert (home / f"extensions/oracles/{host}/Pack.lock").is_file()


def exercise_concurrent_launchers_use_private_logs(host: str, root: Path) -> None:
    spec = HOSTS[host]
    test_root = root / f"{host}-concurrent-launchers"
    home = test_root / "home" / ".aos"
    workspace = test_root / "user-project"
    fake_installer = test_root / "contended-installer"
    arrivals = test_root / "arrivals"
    loser_marker = test_root / "loser-observed"
    release_gate = test_root / "release-winner"
    args_log = test_root / "aos-args"
    workspace.mkdir(parents=True)

    write_executable(
        fake_installer,
        "#!/bin/sh\n"
        "set -eu\n"
        'mkdir -p "$TEST_ARRIVALS"\n'
        'touch "$TEST_ARRIVALS/$$"\n'
        'while [ "$(find "$TEST_ARRIVALS" -type f | wc -l | tr -d " ")" -lt 2 ]; do /bin/sleep 0.01; done\n'
        'lock="$AOS_HOME/extensions/oracles/.install.lock"\n'
        'guard="${lock}.guard"\n'
        'mkdir -p "${lock%/*}"\n'
        'if mkdir "$guard" 2>/dev/null; then\n'
        '  printf "%s\\n" "$$" > "$lock"\n'
        '  while [ ! -e "$TEST_LOSER_MARKER" ]; do /bin/sleep 0.01; done\n'
        '  printf "%s\\n" "winner still provisioning"\n'
        '  while [ ! -e "$TEST_RELEASE_GATE" ]; do /bin/sleep 0.01; done\n'
        '  host="$TEST_EXPECTED_HOST"\n'
        '  mkdir -p "$AOS_HOME/bin" "$AOS_HOME/extensions/oracles/$host"\n'
        f'  printf "%s\\n" \'version = "{ORACLE_VERSION}"\' > "$AOS_HOME/extensions/oracles/$host/Pack.lock"\n'
        '  cat > "$AOS_HOME/bin/aos" <<\'AOS\'\n'
        "#!/bin/sh\n"
        'printf "%s\\n" "$*" >> "$TEST_AOS_ARGS"\n'
        "AOS\n"
        '  chmod 700 "$AOS_HOME/bin/aos"\n'
        '  rm -f "$lock"\n'
        '  rmdir "$guard"\n'
        'else\n'
        '  printf "%s\\n" "aos-oracles: another oracle installation is active for $AOS_HOME" >&2\n'
        '  touch "$TEST_LOSER_MARKER"\n'
        '  /bin/sleep 0.1\n'
        '  exit 1\n'
        'fi\n',
    )
    environment = {
        "HOME": str(test_root / "home"),
        "AOS_HOME": str(home),
        "AOS_HOST": host,
        str(spec["root_var"]): str(ROOT / f"plugins/{host}"),
        "AOS_ORACLES_INSTALLER": str(fake_installer),
        "PATH": "/usr/bin:/bin",
        "TEST_EXPECTED_HOST": host,
        "TEST_ARRIVALS": str(arrivals),
        "TEST_LOSER_MARKER": str(loser_marker),
        "TEST_RELEASE_GATE": str(release_gate),
        "TEST_AOS_ARGS": str(args_log),
    }

    first = launch(host, workspace, environment)
    wait_for_file_count(arrivals, 1, first)
    second = launch(host, workspace, environment)
    wait_for(loser_marker, second)
    wait_for_log_text(
        home / "cache/oracles", "winner still provisioning", (first, second)
    )
    logs = list((home / "cache/oracles").glob(f"{host}-bootstrap.log.*"))
    assert len(logs) == 2, logs
    assert any("winner still provisioning" in path.read_text() for path in logs)
    assert any("another oracle installation is active" in path.read_text() for path in logs)
    release_gate.touch()
    assert_success(first)
    assert_success(second)
    assert [
        line
        for line in args_log.read_text().splitlines()
        if line.endswith(" mcp serve")
    ] == [
        f"--principal {spec['principal']} mcp serve",
        f"--principal {spec['principal']} mcp serve",
    ]
    assert not list((home / "cache/oracles").glob(f"{host}-bootstrap.log.*"))


def exercise_bootstrap_survives_wrapper_timeout(host: str, root: Path) -> None:
    spec = HOSTS[host]
    test_root = root / f"{host}-wrapper-timeout"
    home = test_root / "home" / ".aos"
    workspace = test_root / "user-project"
    fake_installer = test_root / "delayed-installer"
    started_marker = test_root / "installer-started"
    release_gate = test_root / "release-installer"
    args_log = test_root / "aos-args"
    workspace.mkdir(parents=True)

    write_executable(
        fake_installer,
        "#!/bin/sh\n"
        "set -eu\n"
        'host=""\n'
        'while [ "$#" -gt 0 ]; do\n'
        '  case "$1" in --host) shift; host=${1:-} ;; esac\n'
        '  shift\n'
        'done\n'
        '[ "$host" = "$TEST_EXPECTED_HOST" ]\n'
        'touch "$TEST_STARTED_MARKER"\n'
        'while [ ! -e "$TEST_RELEASE_GATE" ]; do /bin/sleep 0.01; done\n'
        'mkdir -p "$AOS_HOME/bin" "$AOS_HOME/extensions/oracles/$host"\n'
        f'printf "%s\\n" \'version = "{ORACLE_VERSION}"\' > "$AOS_HOME/extensions/oracles/$host/Pack.lock"\n'
        'cat > "$AOS_HOME/bin/aos" <<\'AOS\'\n'
        "#!/bin/sh\n"
        'printf "%s\\n" "$*" > "$TEST_AOS_ARGS"\n'
        "AOS\n"
        'chmod 700 "$AOS_HOME/bin/aos"\n',
    )
    environment = {
        "HOME": str(test_root / "home"),
        "AOS_HOME": str(home),
        "AOS_HOST": host,
        str(spec["root_var"]): str(ROOT / f"plugins/{host}"),
        "AOS_ORACLES_INSTALLER": str(fake_installer),
        "AOS_MCP_STARTUP_TIMEOUT_SECS": "1",
        "PATH": "/usr/bin:/bin",
        "TEST_EXPECTED_HOST": host,
        "TEST_STARTED_MARKER": str(started_marker),
        "TEST_RELEASE_GATE": str(release_gate),
        "TEST_AOS_ARGS": str(args_log),
    }

    first = launch(host, workspace, environment)
    wait_for(started_marker, first)
    stdout, stderr = first.communicate(timeout=3)
    assert first.returncode == 1, (first.returncode, stdout, stderr)
    assert stdout == "", stdout
    assert "startup timed out" in stderr
    receipt = home / f"extensions/oracles/{host}/Pack.lock"
    assert not receipt.exists()

    release_gate.touch()
    wait_for_path(receipt)
    environment["AOS_MCP_STARTUP_TIMEOUT_SECS"] = "300"
    retry = launch(host, workspace, environment)
    assert_success(retry)
    assert args_log.read_text().strip() == (
        f"--principal {spec['principal']} mcp serve"
    )


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="aos-host-mcp-") as raw:
        root = Path(raw)
        for host in HOSTS:
            exercise_hook_adapter(host, root)
            exercise_prebootstrap_invalid_principal(host, root)
            exercise_host_plugin_identity(host, root)
            exercise_doctor_rejects_unknown_host(host, root)
            exercise_default_host_without_injection(host, root)
            exercise_transport_failure(host, root)
            exercise_host(host, root)
            exercise_blank_slate_bootstrap(host, root)
            exercise_doctor_waits_for_concurrent_bootstrap(host, root)
            exercise_abandoned_lock_recovery(host, root, "launcher")
            exercise_abandoned_lock_recovery(host, root, "doctor")
            exercise_concurrent_launchers_use_private_logs(host, root)
            exercise_bootstrap_survives_wrapper_timeout(host, root)


if __name__ == "__main__":
    main()
