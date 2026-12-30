#!/usr/bin/env python3
"""Authenticate the fixed Astrid RC1 and check its real AOS daemon binding."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import shutil
import subprocess
import tarfile
import zipfile

from check_installed_qualification import unique_fields

REPOSITORY = "astrid-runtime/astrid"
SOURCE = "c6f8189fd8a95b3f8f8095dc51fc74e904bd6fa8"
TAG = "v2027.1.0-rc.1"
TAG_OBJECT = "cc5cf3349d390a03eba18295f5554ad7e8450c51"
RUN = 52714427471
ARTIFACT = 18225324313
ZIP_SHA256 = "5cf542e81aec8cd812c9003e373f12e490c12b899963a873b016e8b8cab0f9a0"
ARCHIVE_SHA256 = "5b415c3eb6349135a8f2c26aac55cd8eaa5784d83528e32a195d979cbd96c04c"
VERSION = "2027.1.0-rc.1"
TARGET = "x86_64-unknown-linux-gnu"
ARCHIVE = f"astrid-{VERSION}-{TARGET}.tar.gz"
ROOT = ARCHIVE.removesuffix(".tar.gz")
BINARIES = ("astrid", "astrid-daemon", "astrid-build", "astrid-emit", "astrid-storage-provider-fuse")


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def sha256(path: Path) -> str:
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def api(endpoint: str):
    result = subprocess.run(["gh", "api", f"repos/{REPOSITORY}/{endpoint}"],
                            text=True, capture_output=True, timeout=120)
    require(result.returncode == 0, f"Astrid Actions read failed: {result.stderr.strip()}")
    return json.loads(result.stdout)


def authenticate(run: dict, ref: dict, tag: dict, artifact: dict, jobs: list[dict]) -> None:
    require(run["id"] == RUN and run["head_sha"] == SOURCE and
            run["repository"]["full_name"] == REPOSITORY, "RC producer source or repository differs")
    require(run["event"] == "push" and run["head_branch"] == TAG and
            run["path"] == ".github/workflows/release.yml", "RC producer is not the release tag push")
    require(ref["object"]["type"] == "tag" and ref["object"]["sha"] == TAG_OBJECT,
            "RC tag object changed")
    require(tag["sha"] == TAG_OBJECT and tag["tag"] == TAG and
            tag["object"]["type"] == "commit" and tag["object"]["sha"] == SOURCE,
            "RC annotated tag does not bind the source")
    require(tag["verification"]["verified"] is True and
            tag["verification"]["reason"] == "valid", "RC tag signature is not valid")
    require(artifact["id"] == ARTIFACT and artifact["name"] == f"binary-{TARGET}" and
            artifact["expired"] is False and artifact["digest"] == "sha256:" + ZIP_SHA256,
            "RC artifact identity, availability or digest differs")
    require(artifact["workflow_run"]["id"] == RUN and
            artifact["workflow_run"]["head_sha"] == SOURCE, "RC artifact producer differs")
    matching = [job for job in jobs if job["name"] == f"Build ({TARGET})"]
    require(len(matching) == 1 and matching[0]["conclusion"] == "success" and
            matching[0]["head_sha"] == SOURCE, "RC GNU build did not succeed on the source")


def archive_members(archive: Path) -> dict[str, bytes]:
    require(archive.is_file() and not archive.is_symlink() and sha256(archive) == ARCHIVE_SHA256,
            "RC archive differs from the authenticated artifact bytes")
    binaries = {}
    with tarfile.open(archive, "r:gz") as source:
        members = source.getmembers()
        require(len(members) <= 32 and sum(member.size for member in members) <= 2 * 1024**3,
                "RC archive exceeds its size or member bound")
        seen = set()
        allowed = {ROOT, f"{ROOT}/README.md", *(f"{ROOT}/{name}" for name in BINARIES)}
        for member in members:
            name = member.name.rstrip("/") if member.isdir() else member.name
            path = Path(name)
            require(name not in seen and not path.is_absolute() and ".." not in path.parts,
                    "unsafe or duplicate RC archive member")
            seen.add(name)
            require(not member.issym() and not member.islnk() and
                    (member.isfile() or member.isdir()), "redirected or special RC archive member")
            require(name in allowed or name.startswith(f"{ROOT}/LICENSE"),
                    "unexpected RC archive member")
            if name in {f"{ROOT}/{binary}" for binary in BINARIES}:
                require(member.isfile() and bool(member.mode & 0o100), "RC binary is not executable")
                stream = source.extractfile(member)
                require(stream is not None, "RC binary has no archive bytes")
                binaries[path.name] = stream.read()
    require(set(binaries) == set(BINARIES), "RC archive lacks its complete coinstalled tool bundle")
    return binaries


def verify_staged(root: Path) -> tuple[Path, dict[str, str]]:
    require(root.is_absolute() and root.is_dir() and not root.is_symlink(), "unsafe RC bundle root")
    binaries = archive_members(root / ARCHIVE)
    bin_dir = root / "bin"
    require(bin_dir.is_dir() and not bin_dir.is_symlink(), "unsafe RC binary directory")
    digests = {}
    for name, content in binaries.items():
        binary = bin_dir / name
        require(binary.is_file() and not binary.is_symlink() and os.access(binary, os.X_OK),
                "RC tool is missing, redirected or not executable")
        expected = hashlib.sha256(content).hexdigest()
        require(sha256(binary) == expected, f"staged RC tool changed: {name}")
        digests[name] = expected
    return bin_dir, digests


def fetch(root: Path) -> None:
    require(root.is_absolute(), "RC output must be absolute")
    root.mkdir(mode=0o700, parents=True, exist_ok=False)
    proof = {"scope": "Oracle Claude hook compatibility; not signed AOS composition or MCP",
             "source": SOURCE, "tag": TAG, "tag_object": TAG_OBJECT, "producer_run": RUN,
             "artifact_id": ARTIFACT, "artifact_zip_sha256": ZIP_SHA256,
             "archive_sha256": ARCHIVE_SHA256, "target": TARGET, "result": "incomplete"}
    try:
        run = api(f"actions/runs/{RUN}")
        ref, tag = api(f"git/ref/tags/{TAG}"), api(f"git/tags/{TAG_OBJECT}")
        artifact = api(f"actions/artifacts/{ARTIFACT}")
        jobs = api(f"actions/runs/{RUN}/jobs?per_page=100")
        require(jobs["total_count"] == len(jobs["jobs"]), "RC producer job census is incomplete")
        authenticate(run, ref, tag, artifact, jobs["jobs"])
        archive_zip = root / "artifact.zip"
        with archive_zip.open("xb") as output:
            subprocess.run(["gh", "api", f"repos/{REPOSITORY}/actions/artifacts/{ARTIFACT}/zip"],
                           stdout=output, check=True, timeout=300)
        require(sha256(archive_zip) == ZIP_SHA256, "downloaded RC ZIP digest differs")
        with zipfile.ZipFile(archive_zip) as bundle:
            members = bundle.infolist()
            require(len(members) == 1 and members[0].filename == ARCHIVE and
                    members[0].file_size <= 2 * 1024**3, "unexpected RC ZIP member")
            with bundle.open(members[0]) as source, (root / ARCHIVE).open("xb") as output:
                shutil.copyfileobj(source, output)
        binaries = archive_members(root / ARCHIVE)
        bin_dir = root / "bin"
        bin_dir.mkdir(mode=0o700)
        for name, content in binaries.items():
            binary = bin_dir / name
            with binary.open("xb") as output:
                output.write(content)
            binary.chmod(0o700)
        _, proof["binary_sha256"] = verify_staged(root)
        proof["result"] = "authenticated"
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        proof["failure"] = str(error)
        raise
    finally:
        (root / "producer.json").write_text(json.dumps(proof, indent=2) + "\n")


def process_binding(bin_dir: Path, digests: dict[str, str], status: dict,
                    proc_root: Path = Path("/proc")) -> dict:
    require(isinstance(status, dict) and status.get("state") == "running" and status.get("runtime_version") == VERSION,
            "AOS status does not identify a running RC1 runtime")
    pid = status.get("pid")
    require(type(pid) is int and pid > 1, "AOS status has no live daemon PID")
    process = proc_root / str(pid)
    require(process.stat().st_uid == os.getuid(), "RC daemon is not owned by the qualification user")
    executable = process / "exe"
    require(executable.resolve(strict=True) == (bin_dir / "astrid-daemon").resolve(strict=True),
            "AOS daemon is not executing the authenticated RC companion")
    require(sha256(executable) == digests["astrid-daemon"], "live RC daemon executable digest differs")
    return {"pid": pid, "runtime_version": VERSION, "executable": str(executable.resolve()),
            "daemon_sha256": digests["astrid-daemon"]}


def record_binding(root: Path, status_path: Path, output: Path, previous: Path | None = None) -> None:
    bin_dir, digests = verify_staged(root)
    status = json.loads(status_path.read_text(), object_pairs_hook=unique_fields)
    identity = process_binding(bin_dir, digests, status)
    version = subprocess.run([str(bin_dir / "astrid"), "version", "--format", "json"],
                             text=True, capture_output=True, check=True, timeout=30)
    record = json.loads(version.stdout, object_pairs_hook=unique_fields)
    require(isinstance(record, dict) and record.get("version") == VERSION and record.get("commit") == SOURCE,
            "selected RC CLI version or compiled source differs")
    if previous is not None:
        prior = json.loads(previous.read_text(), object_pairs_hook=unique_fields)
        require(isinstance(prior, dict) and type(prior.get("pid")) is int and
                prior["pid"] != identity["pid"], "RC restart did not replace the previous daemon PID")
    identity.update(cli_version=record, cli_sha256=digests["astrid"], source=SOURCE,
                    producer_run=RUN, artifact_id=ARTIFACT)
    output.write_text(json.dumps(identity, indent=2) + "\n")


def redact_diagnostic(text: str, token: str) -> str:
    if token:
        text = text.replace(token, "[credential redacted]")
    text = text.replace("release smoke", "[synthetic prompt redacted]")
    text = re.sub(r"(?i)\bBearer\s+[A-Za-z0-9._~-]+", "Bearer [credential redacted]", text)
    return re.sub(r'(?i)(authorization|api[_-]?key|token)([\s\"\':=]+)([A-Za-z0-9._-]{16,})',
                  r'\1\2[credential redacted]', text)


def collect_daemon_logs(aos_home: Path, evidence: Path, token: str) -> None:
    """Read only bounded, owned telemetry files, never state or key material."""
    directory = aos_home / "runtime/log"
    for ancestor in [aos_home, aos_home / "runtime", directory]:
        require(not ancestor.is_symlink(), "diagnostic log directory is a symlink")
        require(ancestor.is_dir() and ancestor.stat().st_uid == os.getuid(),
                "diagnostic log directory is not owned")
    # The RC telemetry appender uses astrid.<rotation>.log (or astrid.log).
    paths = sorted(path for path in directory.iterdir()
                   if re.fullmatch(r"astrid(?:[.][0-9-]+)?[.]log", path.name))[-3:]
    for index, path in enumerate(paths):
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            info = os.fstat(fd)
            require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid(),
                    "diagnostic telemetry is not an owned regular file")
            os.lseek(fd, max(0, info.st_size - 256 * 1024), os.SEEK_SET)
            text = os.read(fd, 256 * 1024).decode(errors="replace")
            (evidence / f"rc1-hook-failure-telemetry-{index}.log").write_text(
                redact_diagnostic(text, token))
        finally:
            os.close(fd)


def diagnose_hook(root: Path, aos_home: Path, workspace: Path, evidence: Path) -> None:
    """Repeat the same real authenticated AOS call only after the adapter failed.

    This never replaces the adapter gate or turns failure into qualification.
    No runtime/provider wrapper, pack edit, or new authentication token is used.
    """
    report = {"scope": "failure-only diagnostics; not a compatibility pass"}
    token = ""
    try:
        aos = aos_home / "bin/aos"
        status = subprocess.run([str(aos), "status", "--json"], text=True,
                                capture_output=True, check=True, timeout=30)
        status_file = evidence / "status-hook-failure.json"
        status_file.write_text(status.stdout)
        binding = evidence / "rc1-binding-hook-failure.json"
        record_binding(root, status_file, binding)
        identity = json.loads(binding.read_text(), object_pairs_hook=unique_fields)
        # Same session derivation and cached credential as the packaged
        # Claude adapter for the qualifier's fixed synthetic payload.
        session = os.environ.get("ASTRID_SESSION_ID") or (
            "claude-" + hashlib.sha256(b"release-qualification").hexdigest())
        require(re.fullmatch(r"[A-Za-z0-9_-]{1,128}", session) is not None, "invalid diagnostic session")
        credential = aos_home / "cache/oracles/hooks/claude" / f"{session}.token"
        require(credential.is_file() and not credential.is_symlink() and
                credential.stat().st_uid == os.getuid() and
                stat.S_IMODE(credential.stat().st_mode) == 0o600,
                "adapter's existing private session credential is unavailable")
        token = credential.read_text().strip()
        require(re.fullmatch(r"[A-Fa-f0-9]{32,128}", token) is not None, "invalid cached session credential")
        checksum = subprocess.run(["cksum"], input=str(workspace) + "\n", text=True,
                                  capture_output=True, check=True, timeout=10).stdout.split()[0]
        payload = json.dumps({"session_id": "release-qualification", "prompt": "release smoke"})
        command = [str(aos), "--principal", "claude-code", "hook", "--host", "claude",
                   "--session", session, "--event", "user_prompt_submit", "--workspace",
                   "cwd-" + checksum, "--format", "json"]
        response = subprocess.run(command, input=payload, text=True, capture_output=True,
                                  env={**os.environ, "ASTRID_HOOK_TOKEN": token}, timeout=30)
        report.update(exit=response.returncode,
                      stderr=redact_diagnostic(response.stderr, token),
                      stdout_bytes=len(response.stdout.encode()), runtime_binding=identity)
        # Real authenticated registry request, after the failed gate only.
        # Verbose list prints names/source identities/counts, not env values.
        try:
            metadata = subprocess.run([str(aos), "--principal", "claude-code", "capsule",
                                       "list", "--verbose"], text=True, capture_output=True,
                                      timeout=30)
            report["claude_registry"] = {"exit": metadata.returncode,
                "stdout": redact_diagnostic(metadata.stdout, token),
                "stderr": redact_diagnostic(metadata.stderr, token)}
        except subprocess.SubprocessError as error:
            report["claude_registry_error"] = redact_diagnostic(str(error), token)
        try:
            collect_daemon_logs(aos_home, evidence, token)
        except (OSError, ValueError) as error:
            report["telemetry_error"] = redact_diagnostic(str(error), token)
        # The daemon's own open stderr can be an unlinked private boot log.
        # Read only a bounded regular file belonging to the already verified
        # current-user RC process, never pipes, state volumes, or key files.
        fd = os.open(f"/proc/{identity['pid']}/fd/2", os.O_RDONLY | os.O_NONBLOCK)
        try:
            metadata = os.fstat(fd)
            require(stat.S_ISREG(metadata.st_mode) and metadata.st_uid == os.getuid(),
                    "verified daemon stderr is not an owned regular file")
            os.lseek(fd, max(0, metadata.st_size - 256 * 1024), os.SEEK_SET)
            text = os.read(fd, 256 * 1024).decode(errors="replace")
            (evidence / "rc1-hook-failure-daemon.log").write_text(redact_diagnostic(text, token))
        finally:
            os.close(fd)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        report["diagnostic_error"] = redact_diagnostic(str(error), token)
    (evidence / "hook-direct-diagnostic.json").write_text(json.dumps(report, indent=2) + "\n")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    download = sub.add_parser("fetch")
    download.add_argument("output", type=Path)
    staged = sub.add_parser("verify-staged")
    staged.add_argument("bundle", type=Path)
    binding = sub.add_parser("record-binding")
    binding.add_argument("bundle", type=Path)
    binding.add_argument("status", type=Path)
    binding.add_argument("output", type=Path)
    binding.add_argument("--previous", type=Path)
    diagnostic = sub.add_parser("diagnose-hook")
    diagnostic.add_argument("bundle", type=Path)
    diagnostic.add_argument("aos_home", type=Path)
    diagnostic.add_argument("workspace", type=Path)
    diagnostic.add_argument("evidence", type=Path)
    args = parser.parse_args()
    if args.command == "fetch":
        fetch(args.output)
    elif args.command == "verify-staged":
        print(verify_staged(args.bundle)[0])
    elif args.command == "record-binding":
        record_binding(args.bundle, args.status, args.output, args.previous)
    else:
        diagnose_hook(args.bundle, args.aos_home, args.workspace, args.evidence)


if __name__ == "__main__":
    main()
