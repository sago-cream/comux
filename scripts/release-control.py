#!/usr/bin/env python3
"""Prepare, seal and verify desktop releases. Runs without signing credentials."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

VERSION = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")
SHA = re.compile(r"[0-9a-f]{40}")
ROOT = Path(__file__).resolve().parents[1]
CONFIG = json.loads((ROOT / "release/config.json").read_text())
CANDIDATE = ROOT / "release/candidate.json"
NOTES = ROOT / "release/notes.md"


def cmd(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True).strip()


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def version_tuple(value):
    require(VERSION.fullmatch(value), "Version must be X.Y.Z")
    return tuple(map(int, value.split(".")))


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n")


def candidate():
    value = json.loads(CANDIDATE.read_text())
    version_tuple(value["version"])
    require(value["schemaVersion"] == 1 and SHA.fullmatch(value["changesThroughSha"]), "Invalid candidate")
    require((ROOT / "VERSION").read_text().strip() == value["version"], "VERSION differs from the release candidate")
    notes = NOTES.read_text().strip()
    require(notes and "TODO:" not in notes, "Review the release notes before building")
    return value


def prepare(requested):
    require(cmd("git", "status", "--porcelain") == "", "Start with a clean checkout of main")
    require(cmd("git", "rev-parse", "HEAD") == cmd("git", "rev-parse", "origin/main"), "Fetch origin/main and prepare from it")
    releases = json.loads(cmd("gh", "release", "list", "--limit", "100", "--json", "tagName,isDraft,isPrerelease"))
    released = [r["tagName"][1:] for r in releases if not r["isDraft"] and not r["isPrerelease"] and r["tagName"].startswith("v") and VERSION.fullmatch(r["tagName"][1:])]
    previous = max(released, key=version_tuple) if released else None
    current = (ROOT / "VERSION").read_text().strip()
    next_version = requested or (current if not previous or version_tuple(current) > version_tuple(previous) else ".".join(map(str, (*version_tuple(previous)[:2], version_tuple(previous)[2] + 1))))
    require(not previous or version_tuple(next_version) > version_tuple(previous), "Version must increase")
    version_tuple(next_version)
    if CANDIDATE.exists():
        pending = json.loads(CANDIDATE.read_text())["version"]
        require(pending in released, f"Candidate {pending} is still pending publication. Do not overwrite it.")
    ref = f"v{previous}" if previous else None
    if ref:
        cmd("git", "merge-base", "--is-ancestor", ref, "HEAD")
    args = ["git", "log", "--first-parent", "--format=%s"]
    if ref:
        args.append(f"{ref}..HEAD")
    changes = cmd(*args).splitlines()
    public = [re.sub(r"^(feat|fix|perf)(\([^)]*\))?!?:\s*", "", x) for x in changes if re.match(r"^(feat|fix|perf)(\((?!ci\b|release\b)[^)]*\))?!?:", x)]
    notes = "\n".join("- " + x for x in public) or "TODO: write customer-facing release notes"
    CANDIDATE.parent.mkdir(exist_ok=True)
    write_json(CANDIDATE, {"schemaVersion": 1, "version": next_version, "previousVersion": previous, "changesThroughSha": cmd("git", "rev-parse", "HEAD")})
    NOTES.write_text("## What's Changed\n\n" + notes + "\n")
    (ROOT / "VERSION").write_text(next_version + "\n")
    print(f"Prepared {next_version}; review release/notes.md and merge the preparation PR.")


def start():
    c = candidate()
    tag = f"v{c['version']}"
    require(cmd("git", "status", "--porcelain") == "", "Start from a clean main checkout")
    head = cmd("git", "rev-parse", "HEAD")
    require(head == cmd("git", "rev-parse", "origin/main"), "Fetch and check out origin/main")
    files = cmd("git", "diff", "--name-only", c["changesThroughSha"], head).splitlines()
    require(set(files) <= {"VERSION", "release/candidate.json", "release/notes.md"}, "Main changed beyond the reviewed preparation; update the preparation before tagging.")
    existing = cmd("git", "ls-remote", "origin", f"refs/tags/{tag}", f"refs/tags/{tag}^{{}}")
    if existing:
        require(existing.splitlines()[-1].split()[0] == head, "Existing remote tag points to a different source. Do not move it.")
    else:
        local = cmd("git", "tag", "--list", tag)
        if local:
            require(cmd("git", "rev-parse", f"refs/tags/{tag}^{{commit}}") == head, "Existing local tag points to different source")
        else:
            cmd("git", "tag", tag, head)
        cmd("git", "push", "origin", f"refs/tags/{tag}")
    print(cmd("gh", "workflow", "run", "release-candidate.yml", "--ref", tag, "-f", f"tag={tag}"))
    print(f"Candidate requested for {tag}; monitor the run and resume pending notarization if needed.")


def asset_names(tag):
    return [name.format(version=tag[1:]) for name in CONFIG["assets"]]


def check_tag(tag):
    c = candidate()
    require(tag == f"v{c['version']}", "Tag does not match the reviewed candidate")
    head = cmd("git", "rev-parse", "HEAD")
    require(head == cmd("git", "rev-parse", f"refs/tags/{tag}^{{commit}}"), "Tag must identify this checkout")
    cmd("git", "merge-base", "--is-ancestor", head, "origin/main")
    cmd("git", "merge-base", "--is-ancestor", c["changesThroughSha"], head)
    files = cmd("git", "diff", "--name-only", c["changesThroughSha"], head).splitlines()
    require(set(files) <= {"VERSION", "release/candidate.json", "release/notes.md"}, "Tagged source contains changes beyond reviewed preparation")
    require(head == os.environ.get("GITHUB_SHA", head), "Dispatch from the release tag")
    return head


def digest(path):
    with path.open("rb") as f:
        h = hashlib.sha256()
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
        return h.hexdigest()


def inventory(directory, names):
    require(set(p.name for p in directory.iterdir()) == set(names), "Candidate asset set differs")
    require(all((directory / n).is_file() and not (directory / n).is_symlink() for n in names), "Candidate contains non-regular assets")
    return {n: digest(directory / n) for n in names}


def seal(tag, source, target):
    head = check_tag(tag)
    target.mkdir(parents=True)
    names = asset_names(tag)
    for name in names:
        shutil.copyfile(source / name, target / name)
    write_json(target / "manifest.json", {"schemaVersion": 1, "tag": tag, "sourceSha": head, "runId": os.environ["GITHUB_RUN_ID"], "runAttempt": os.environ["GITHUB_RUN_ATTEMPT"], "candidate": candidate(), "files": inventory(target, names)})
    print("Sealed tested candidate assets.")


def verify_run(run_id, attempt):
    require(run_id.isdecimal() and attempt.isdecimal(), "Choose candidate run and attempt")
    repo = os.environ["GITHUB_REPOSITORY"]
    run = json.loads(cmd("gh", "api", f"repos/{repo}/actions/runs/{run_id}"))
    require(run["conclusion"] == "success" and str(run["run_attempt"]) == attempt and run["path"].split("@")[0] == ".github/workflows/release-candidate.yml" and run["event"] == "workflow_dispatch" and run["repository"]["full_name"] == repo, "Select a successful release candidate workflow from this repository")
    return run


def publish(run_id, attempt, directory):
    run = verify_run(run_id, attempt)
    manifest_path = directory / "manifest.json"
    m = json.loads(manifest_path.read_text())
    c = candidate()
    tag = f"v{c['version']}"
    require(m["schemaVersion"] == 1 and m["tag"] == tag and m["candidate"] == c and m["sourceSha"] == run["head_sha"] and m["runId"] == run_id and m["runAttempt"] == attempt and run["head_branch"] == tag, "Candidate provenance mismatch")
    require(cmd("git", "rev-parse", f"refs/tags/{tag}^{{commit}}") == m["sourceSha"], "Tag changed")
    remote = cmd("git", "ls-remote", "origin", f"refs/tags/{tag}", f"refs/tags/{tag}^{{}}")
    require(remote and remote.splitlines()[-1].split()[0] == m["sourceSha"], "Remote tag changed")
    cmd("git", "merge-base", "--is-ancestor", m["sourceSha"], "origin/main")
    names = asset_names(tag)
    require(set(p.name for p in directory.iterdir()) == set(names) | {"manifest.json"}, "Unexpected candidate assets")
    require({n: digest(directory / n) for n in names} == m["files"], "Candidate checksum mismatch")
    release = json.loads(cmd("gh", "release", "view", tag, "--json", "assets,isDraft,isPrerelease"))
    require(not release["isPrerelease"] and {x["name"] for x in release["assets"]} == set(names), "Draft asset set differs from candidate")
    with tempfile.TemporaryDirectory() as tmp:
        cmd("gh", "release", "download", tag, "--pattern", "*", "--dir", tmp)
        require(inventory(Path(tmp), names) == m["files"], "Release asset bytes differ from tested candidate")
    if release["isDraft"]:
        notes = NOTES.read_text().rstrip() + f"\n\nSource: {m['sourceSha']}\nCandidate run: {run_id}\n"
        with tempfile.NamedTemporaryFile(mode="w") as f:
            f.write(notes)
            f.flush()
            cmd("gh", "release", "edit", tag, "--title", tag, "--draft=false", "--latest", "--notes-file", f.name)
    with open(os.environ["GITHUB_OUTPUT"], "a") as out:
        out.write(f"tag={tag}\n")
    print(f"Published verified candidate {tag}.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="operation", required=True)
    p = sub.add_parser("prepare")
    p.add_argument("--version")
    sub.add_parser("start")
    p = sub.add_parser("check-tag")
    p.add_argument("tag")
    p = sub.add_parser("seal")
    p.add_argument("tag")
    p.add_argument("source", type=Path)
    p.add_argument("target", type=Path)
    p = sub.add_parser("publish")
    p.add_argument("run_id")
    p.add_argument("attempt")
    p.add_argument("directory", type=Path)
    a = parser.parse_args()
    if a.operation == "prepare":
        prepare(a.version)
    elif a.operation == "start":
        start()
    elif a.operation == "check-tag":
        check_tag(a.tag)
    elif a.operation == "seal":
        seal(a.tag, a.source, a.target)
    else:
        publish(a.run_id, a.attempt, a.directory)
