"""Verify the shipped Oros production subset before reporting its upstream revision."""

import hashlib
from pathlib import Path
import tomllib

ROOT = Path(__file__).resolve().parent.parent
OROS = ROOT / "vendor/oros"
# https://github.com/lIlIIlIll/oros: src/core/cjpm.toml, src/core/src/oros.cj,
# production json, serialization, binary, bytes, io, concurrent, time, and licenses.
REVISION = "80f3672163febec4314ac1713a42d0351e4343a3"
# Includes the llm4cj negative-zero patch in lib_json_direct_reader and lib_json_parser_core.
DIGEST = "52adc637c969497e600ab9c2f644bee717d07908bae1c35fd3300bc1c4cd6909"

manifest = tomllib.loads((ROOT / "cjpm.toml").read_text())
for section in ("dependencies", "test-dependencies"):
    if manifest.get(section) != {"oros": {"path": "vendor/oros"}}:
        raise SystemExit(f"[{section}] must use the bundled Oros module")
if tomllib.loads((ROOT / "cjpm.lock").read_text())["requires"]:
    raise SystemExit("unexpected external dependency in cjpm.lock")

files = [OROS / "cjpm.toml", OROS / "LICENSE"]
for folder in ("src", "third_party"):
    files.extend(p for p in (OROS / folder).rglob("*") if p.is_file())
digest = hashlib.sha256()
for path in sorted(files, key=str):
    checksum = hashlib.sha256(path.read_bytes()).hexdigest()
    digest.update(f"{checksum}  {path.relative_to(OROS).as_posix()}\n".encode())
if digest.hexdigest() != DIGEST:
    raise SystemExit(f"bundled Oros files differ from the patched {REVISION} snapshot")
print(REVISION)
