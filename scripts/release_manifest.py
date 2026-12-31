#!/usr/bin/env python3
"""Write machine-readable evidence for one exact llm4cj release candidate."""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def coverage() -> dict[str, float]:
    lines: list[int] = []
    branches: list[int] = []
    for raw in (ROOT / "coverage/lcov.info").read_text().splitlines():
        if raw.startswith("DA:"):
            lines.append(int(raw.split(",", 1)[1]))
        elif raw.startswith("BRDA:"):
            value = raw.rsplit(",", 1)[1]
            branches.append(0 if value == "-" else int(value))
    return {
        "linePercent": round(100.0 * sum(v > 0 for v in lines) / len(lines), 1),
        "branchPercent": round(100.0 * sum(v > 0 for v in branches) / len(branches), 1),
    }


def provider_smoke(directory: Path | None, provenance: Path | None, candidate: str) -> dict:
    if directory is None and provenance is None:
        return {"status": "skipped", "artifactCount": 0}
    if directory is None or provenance is None:
        raise SystemExit("provider smoke requires both evidence and provenance")
    source = json.loads(provenance.read_text(encoding="utf-8"))
    if source.get("workflowPath") != ".github/workflows/provider-smoke.yml" or source.get("event") != "workflow_dispatch":
        raise SystemExit("provider smoke provenance identifies an untrusted workflow")
    if source.get("headBranch") != "main" or source.get("headSha") != candidate or source.get("conclusion") != "success":
        raise SystemExit("provider smoke provenance does not match the release candidate")
    expected = {"openai-responses", "openai-chat", "anthropic-messages", "deepseek-responses", "deepseek-chat", "deepseek-messages"}
    digests = source.get("artifactDigests")
    if not isinstance(digests, dict) or set(digests) != {f"provider-smoke-{name}" for name in expected}:
        raise SystemExit("provider smoke provenance has an incomplete artifact digest set")
    records = [json.loads(path.read_text(encoding="utf-8")) for path in directory.glob("*.json")]
    passed = {item.get("dialect") for item in records
              if item.get("status") == "passed" and item.get("candidate_sha") == candidate}
    if len(records) != len(expected) or passed != expected:
        raise SystemExit("provider smoke requires six successful candidate artifacts")
    return {
        "status": "passed", "candidateCommit": candidate, "artifactCount": len(records),
        "runId": source["runId"], "workflowId": source["workflowId"],
        "workflowPath": source["workflowPath"], "artifactDigests": digests,
    }


parser = argparse.ArgumentParser()
parser.add_argument("--output", type=Path, required=True)
parser.add_argument("--version", required=True)
parser.add_argument("--source-commit", required=True)
parser.add_argument("--oros-commit", required=True)
parser.add_argument("--cjc-version", required=True)
parser.add_argument("--cjpm-version", required=True)
parser.add_argument("--smoke-evidence", type=Path)
parser.add_argument("--smoke-provenance", type=Path)
parser.add_argument("--api-compatibility", type=Path, required=True)
args = parser.parse_args()
smoke = provider_smoke(args.smoke_evidence, args.smoke_provenance, args.source_commit)
api_compatibility = json.loads(args.api_compatibility.read_text(encoding="utf-8"))

evidence = {
    "package": "llm4cj",
    "version": args.version,
    "packageVersion": args.version.split("-rc", 1)[0],
    "prerelease": "-rc" in args.version,
    "tag": f"v{args.version}",
    "sourceCommit": args.source_commit,
    "dependencies": {"oros": {
        "resolvedCommit": args.oros_commit, "path": "vendor/oros",
        "patches": ["preserve negative-zero lexemes in scalar and array DOM reads"],
    }},
    "toolchain": {"cjc": args.cjc_version, "cjpm": args.cjpm_version},
    "coverage": coverage(),
    "contracts": {
        "publicApiSha256": sha256(ROOT / "contract/public-api.txt"),
        "errorCodesSha256": sha256(ROOT / "contract/error-codes.txt"),
        "fixtureDigest": (ROOT / "contract/fixture-digest.txt").read_text().strip(),
        "apiCompatibilitySha256": sha256(args.api_compatibility),
        "apiCompatibility": api_compatibility,
    },
    "providerSmoke": smoke,
    "consumerContracts": [
        {"name": name, "sourceCommit": args.source_commit, "fixture": f"support/{name}"}
        for name in ("external_consumer", "experimental_consumer", "transcript_consumer")
    ],
    "gates": [
        "check", "coverage", "contract", "stable API versus release tag",
        "exact Git stable consumer", "exact Git experimental consumer",
        "exact Git transcript consumer",
    ] + (["provider smoke"] if smoke["status"] == "passed" else []),
}
args.output.write_text(json.dumps(evidence, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
