#!/usr/bin/env python3
"""Authenticate the fixed Astrid RC1 and check its real AOS daemon binding."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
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
    args = parser.parse_args()
    if args.command == "fetch":
        fetch(args.output)
    elif args.command == "verify-staged":
        print(verify_staged(args.bundle)[0])
    else:
        record_binding(args.bundle, args.status, args.output, args.previous)


if __name__ == "__main__":
    main()
