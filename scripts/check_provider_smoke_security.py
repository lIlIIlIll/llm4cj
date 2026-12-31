#!/usr/bin/env python3
"""Fail if provider secrets can be exposed to an arbitrary candidate checkout."""

import json
import subprocess
import tempfile
from pathlib import Path

workflow = (Path(__file__).resolve().parent.parent / ".github/workflows/provider-smoke.yml").read_text(encoding="utf-8")
release = (Path(__file__).resolve().parent.parent / ".github/workflows/release.yml").read_text(encoding="utf-8")

required = [
    "if: github.ref == 'refs/heads/main'",
    "environment: provider-smoke",
    "ref: ${{ github.sha }}",
    'test "${REQUESTED_SHA}" = "${TRUSTED_SHA}"',
]
missing = [value for value in required if value not in workflow]
if missing:
    raise SystemExit(f"provider smoke trust boundary drifted; missing={missing}")
if "ref: ${{ inputs.candidate_sha }}" in workflow:
    raise SystemExit("provider smoke must not checkout candidate-controlled code in the secret-bearing job")

release_required = [
    "if: github.ref == 'refs/heads/main' && github.ref_protected",
    "ref: ${{ github.sha }}",
    'test "$(git rev-parse --verify "refs/tags/${RELEASE_TAG}^{commit}")" = "$GITHUB_SHA"',
    "Verify provider smoke run provenance",
    "scripts/verify_provider_smoke_run.py",
    "PROVIDER_SMOKE_PROVENANCE:",
]
release_missing = [value for value in release_required if value not in release]
if release_missing:
    raise SystemExit(f"release smoke provenance boundary drifted; missing={release_missing}")

with tempfile.TemporaryDirectory() as raw:
    temp = Path(raw)
    candidate = "a" * 40
    run_id = 42
    run = {
        "id": run_id,
        "workflow_id": 7,
        "path": ".github/workflows/provider-smoke.yml@main",
        "event": "workflow_dispatch",
        "head_branch": "main",
        "head_sha": candidate,
        "status": "completed",
        "conclusion": "success",
    }
    names = [
        "openai-responses", "openai-chat", "anthropic-messages",
        "deepseek-responses", "deepseek-chat", "deepseek-messages",
    ]
    artifacts = {"artifacts": [
        {
            "name": f"provider-smoke-{name}", "expired": False,
            "digest": f"sha256:{index:064x}",
            "workflow_run": {"id": run_id, "head_sha": candidate},
        }
        for index, name in enumerate(names, 1)
    ]}
    run_path = temp / "run.json"
    artifacts_path = temp / "artifacts.json"
    output_path = temp / "provenance.json"
    run_path.write_text(json.dumps(run), encoding="utf-8")
    artifacts_path.write_text(json.dumps(artifacts), encoding="utf-8")
    verifier = Path(__file__).resolve().parent / "verify_provider_smoke_run.py"
    command = [str(verifier), "--run", str(run_path), "--artifacts", str(artifacts_path), "--run-id", str(run_id), "--candidate", candidate, "--output", str(output_path)]
    subprocess.run(command, check=True, capture_output=True, text=True)
    # Exercise the actual manifest CLI without requiring a prior coverage build.
    script = temp / "scripts/release_manifest.py"
    script.parent.mkdir()
    script.write_bytes(verifier.with_name(script.name).read_bytes())
    (temp / "coverage").mkdir()
    (temp / "coverage/lcov.info").write_text("DA:1,1\nBRDA:1,0,0,1\n")
    (temp / "contract").symlink_to(verifier.parent.parent / "contract", target_is_directory=True)
    report = temp / "release.json"
    api = temp / "api.json"
    api.write_text("{}")
    manifest = ["python3", str(script), "--output", str(report), "--version", "0.3.0",
                "--source-commit", candidate, "--oros-commit", "b" * 40, "--cjc-version", "1.1.0",
                "--cjpm-version", "1.1.0", "--api-compatibility", str(api)]
    subprocess.run(manifest, check=True)
    skipped = json.loads(report.read_text())
    if skipped["providerSmoke"] != {"status": "skipped", "artifactCount": 0} or "provider smoke" in skipped["gates"]:
        raise SystemExit("release claimed unrequested live evidence")
    rc = manifest.copy()
    rc[rc.index("--version") + 1] = "0.3.0-rc1"
    subprocess.run(rc, check=True)
    candidate_report = json.loads(report.read_text())
    if (candidate_report["tag"] != "v0.3.0-rc1" or candidate_report["packageVersion"] != "0.3.0"
            or not candidate_report["prerelease"] or skipped["prerelease"]):
        raise SystemExit("release manifest confused a candidate with a stable release")
    evidence = temp / "evidence"
    evidence.mkdir()
    for name in names:
        (evidence / f"{name}.json").write_text(json.dumps(
            {"candidate_sha": candidate, "dialect": name, "status": "passed"}))
    files = ["--smoke-evidence", str(evidence)]
    origin = ["--smoke-provenance", str(output_path)]
    subprocess.run(manifest + files + origin, check=True)
    verified = json.loads(report.read_text())
    if (verified["providerSmoke"]["status"] != "passed" or verified["providerSmoke"]["artifactCount"] != 6
            or verified["gates"] != skipped["gates"] + ["provider smoke"]):
        raise SystemExit("release omitted verified live evidence")
    (evidence / "openai-chat.json").unlink()
    for options in (files, origin, files + origin):
        if subprocess.run(manifest + options, capture_output=True).returncode == 0:
            raise SystemExit("release silently skipped incomplete provider evidence")

    run["workflow_id"] = 8
    run["path"] = ".github/workflows/forged.yml@main"
    run_path.write_text(json.dumps(run), encoding="utf-8")
    forged = subprocess.run(command, check=False, capture_output=True, text=True)
    if forged.returncode == 0:
        raise SystemExit("release accepted provider smoke artifacts from another workflow")

print("provider smoke trust boundary passed")
