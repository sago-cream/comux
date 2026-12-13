#!/usr/bin/env python3
"""Build once, retain the submitted archive, and staple the same signed app."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CONFIG = json.loads((ROOT / "release/config.json").read_text())


def run(args, capture=False):
    try:
        return subprocess.run(args, cwd=ROOT, check=True, text=True, stdout=subprocess.PIPE if capture else None).stdout
    except subprocess.CalledProcessError as error:
        raise SystemExit(f"{args[0]} failed with status {error.returncode}") from None


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def digest(path):
    with path.open("rb") as f:
        h = hashlib.sha256()
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
        return h.hexdigest()


def credentials():
    team = os.environ["APPLE_NOTARY_TEAM_ID"]
    require(re.fullmatch(r"[A-Z0-9]+", team), "Invalid Apple team")
    auth = ["--apple-id", os.environ["APPLE_NOTARY_APPLE_ID"], "--team-id", team, "--password", os.environ["APPLE_NOTARY_PASSWORD"]]
    require(all(auth[1::2]), "Missing Apple notarization credentials")
    return team, auth


def verify_app(app, version, team):
    require(app.is_dir(), "Signed app is missing")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    require(info["CFBundleShortVersionString"] == version, "App version differs from requested version")
    requirement = f'anchor apple generic and certificate leaf[subject.OU] = "{team}" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
    run(["codesign", "--verify", "--deep", "--strict", "-R", "=" + requirement, str(app)])


def record(directory, tag, source, archive, cask, submission):
    value = {"schemaVersion": 1, "repository": os.environ["GITHUB_REPOSITORY"], "tag": tag, "sourceSha": source, "submissionId": submission, "archiveSha": digest(archive), "caskSha": digest(cask)}
    (directory / "state.json").write_text(json.dumps(value, indent=2) + "\n")


def validate_state(directory, tag, source):
    state = json.loads((directory / "state.json").read_text())
    require(state["schemaVersion"] == 1 and state["repository"] == os.environ["GITHUB_REPOSITORY"] and state["tag"] == tag and state["sourceSha"] == source, "Notarization provenance mismatch")
    require(re.fullmatch(r"[a-fA-F0-9-]{36}", state["submissionId"]), "Invalid Apple submission ID")
    require(digest(directory / "candidate.zip") == state["archiveSha"] and digest(directory / "cask.rb") == state["caskSha"], "Notarization candidate checksum mismatch")
    return state


def output(name, value):
    with open(os.environ["GITHUB_OUTPUT"], "a") as f:
        f.write(f"{name}={value}\n")


def main(tag, directory, final, resume):
    require(re.fullmatch(r"v\d+\.\d+\.\d+", tag), "Invalid release tag")
    team, auth = credentials()
    source = run(["git", "rev-parse", "HEAD"], True).strip()
    version = tag[1:]
    notary = ["xcrun", "notarytool"]
    if not resume:
        directory.mkdir(parents=True, exist_ok=False)
        command = [arg.format(version=version) for arg in CONFIG["package"]]
        run(command)
        shutil.copyfile(ROOT / CONFIG["archive"].format(version=version), directory / "candidate.zip")
        shutil.copyfile(ROOT / CONFIG["cask"], directory / "cask.rb")
        with tempfile.TemporaryDirectory() as tmp:
            run(["ditto", "-x", "-k", str(directory / "candidate.zip"), tmp])
            verify_app(Path(tmp) / CONFIG["app"], version, team)
        submission = json.loads(run(notary + ["submit", str(directory / "candidate.zip"), *auth, "--no-progress", "--output-format", "json"], True))["id"]
        record(directory, tag, source, directory / "candidate.zip", directory / "cask.rb", submission)
    state = validate_state(directory, tag, source)
    submission = state["submissionId"]
    subprocess.run(notary + ["wait", submission, *auth, "--timeout", "5m", "--no-progress"], cwd=ROOT, check=False)
    status = json.loads(run(notary + ["info", submission, *auth, "--output-format", "json"], True))["status"]
    if status == "In Progress":
        output("pending", "true")
        return
    require(status == "Accepted", f"Apple notarization status: {status}; inspect the submission log")
    final.mkdir(parents=True, exist_ok=False)
    archive_name = Path(CONFIG["archive"].format(version=version)).name
    with tempfile.TemporaryDirectory() as tmp:
        run(["ditto", "-x", "-k", str(directory / "candidate.zip"), tmp])
        app = Path(tmp) / CONFIG["app"]
        verify_app(app, version, team)
        run(["xcrun", "stapler", "staple", str(app)])
        run(["xcrun", "stapler", "validate", str(app)])
        verify_app(app, version, team)
        run(["spctl", "--assess", "--type", "execute", "--verbose=2", str(app)])
        run(["ditto", "-c", "-k", "--keepParent", str(app), str(final / archive_name)])
    sha = digest(final / archive_name)
    old = state["archiveSha"]
    cask = (directory / "cask.rb").read_text()
    require(cask.count(old) == 1 and f'version "{version}"' in cask, "Cask does not identify submitted archive")
    cask = cask.replace(old, sha)
    cask_file = final / Path(CONFIG["cask"]).name
    cask_file.write_text(cask)
    run(["ruby", "-c", str(cask_file)])
    (final / "SHA256SUMS").write_text(f"{sha}  {archive_name}\n")
    output("assets", str(final))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag")
    parser.add_argument("directory", type=Path)
    parser.add_argument("final", type=Path)
    parser.add_argument("--resume", action="store_true")
    a = parser.parse_args()
    main(a.tag, a.directory, a.final, a.resume)
