#!/usr/bin/env python3
"""Bind a disposable consumer to the checkout or the exact Git release candidate."""

import json
from pathlib import Path
import sys
import tomllib

manifest, kind, value = sys.argv[1:]
path = Path(manifest)
text = path.read_text(encoding="utf-8")
original = 'llm4cj = { path = "../.." }'
if text.count(original) != 1 or kind not in ("path", "tag", "commitId") or not value:
    raise SystemExit("consumer dependency shape or selector is invalid")
fields = {} if kind == "path" else {"git": "https://github.com/lIlIIlIll/llm4cj.git"}
fields[kind] = value
binding = ", ".join(f"{key} = {json.dumps(item, ensure_ascii=False)}" for key, item in fields.items())
updated = text.replace(original, "llm4cj = { " + binding + " }")
if tomllib.loads(updated)["dependencies"]["llm4cj"] != fields:
    raise SystemExit("consumer dependency did not resolve to the requested selector")
path.write_text(updated, encoding="utf-8")
