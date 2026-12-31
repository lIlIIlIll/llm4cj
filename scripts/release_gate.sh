#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
version=${1:-}
if [[ ! "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-rc[1-9][0-9]*)?$ ]]; then
  printf 'usage: scripts/release_gate.sh <major.minor.patch[-rcN]>\n' >&2
  exit 2
fi

cd "$root"
if [[ -n "$(git status --porcelain)" ]]; then
  printf 'release gate requires a clean checkout\n' >&2
  exit 2
fi
if ! grep -Fxq "version = \"${version%-rc*}\"" cjpm.toml; then
  printf 'manifest version does not match %s\n' "$version" >&2
  exit 2
fi
candidate=$(git rev-parse HEAD)
if [[ ! "$candidate" =~ ^[0-9a-f]{40}$ ]]; then
  printf 'cannot resolve candidate commit\n' >&2
  exit 2
fi
if ! git ls-files --error-unmatch cjpm.lock >/dev/null 2>&1; then
  printf 'release gate requires a tracked cjpm.lock\n' >&2
  exit 2
fi
smoke_dir=${PROVIDER_SMOKE_EVIDENCE_DIR:-}
smoke_provenance=${PROVIDER_SMOKE_PROVENANCE:-}
smoke_args=()
if [[ -n "$smoke_dir" || -n "$smoke_provenance" ]]; then
  if [[ ! -d "$smoke_dir" || ! -f "$smoke_provenance" ]]; then
    echo 'set both PROVIDER_SMOKE_EVIDENCE_DIR and PROVIDER_SMOKE_PROVENANCE or neither' >&2
    exit 2
  fi
  smoke_args=(--smoke-evidence "$smoke_dir" --smoke-provenance "$smoke_provenance")
else
  echo 'Provider Smoke skipped: no live evidence requested'
fi

scripts/check.sh
scripts/coverage.sh

consumer_root=$(mktemp -d -t llm4cj-consumer.XXXXXX)
experimental_consumer_root=$(mktemp -d -t llm4cj-experimental-consumer.XXXXXX)
transcript_consumer_root=$(mktemp -d -t llm4cj-transcript-consumer.XXXXXX)
trap 'rm -rf -- "$consumer_root" "$experimental_consumer_root" "$transcript_consumer_root"' EXIT
cp -a support/external_consumer/. "$consumer_root/"
python3 - "$consumer_root/cjpm.toml" "$candidate" <<'PY'
import pathlib, re, sys
path, candidate = pathlib.Path(sys.argv[1]), sys.argv[2]
text = path.read_text()
text, count = re.subn(r'llm4cj = \{ git = "([^"]+)", tag = "[^"]+" \}', rf'llm4cj = {{ git = "\1", commitId = "{candidate}" }}', text)
if count != 1:
    raise SystemExit("external consumer dependency shape drifted")
path.write_text(text)
PY
python3 "$root/scripts/consumer_compile.py" "$consumer_root" bash -euo pipefail -s -- "$candidate" <<'SH'
  candidate=$1
  cjpm check
  cjpm build
  cjpm test
  target/release/bin/main
  if grep -R -E '/home/|\.\./' cjpm.toml cjpm.lock src; then
    printf 'external consumer contains a local path fallback\n' >&2
    exit 1
  fi
  if ! grep -Fq "commitId = \"$candidate\"" cjpm.toml; then
    printf 'external consumer is not pinned to the candidate commit\n' >&2
    exit 1
  fi
SH

cp -a support/experimental_consumer/. "$experimental_consumer_root/"
python3 - "$experimental_consumer_root/cjpm.toml" "$candidate" <<'PY'
import pathlib, re, sys
path, candidate = pathlib.Path(sys.argv[1]), sys.argv[2]
text = path.read_text()
text, count = re.subn(r'llm4cj = \{ git = "([^"]+)", tag = "[^"]+" \}', rf'llm4cj = {{ git = "\1", commitId = "{candidate}" }}', text)
if count != 1:
    raise SystemExit("experimental consumer dependency shape drifted")
path.write_text(text)
PY
python3 "$root/scripts/consumer_compile.py" "$experimental_consumer_root" bash -euo pipefail -s <<'SH'
  cjpm check
  cjpm build
  target/release/bin/main
SH

cp -a support/transcript_consumer/. "$transcript_consumer_root/"
python3 - "$transcript_consumer_root/cjpm.toml" "$candidate" <<'PY'
import pathlib, re, sys
path, candidate = pathlib.Path(sys.argv[1]), sys.argv[2]
text = path.read_text()
text, count = re.subn(r'llm4cj = \{ git = "([^"]+)", tag = "[^"]+" \}', rf'llm4cj = {{ git = "\1", commitId = "{candidate}" }}', text)
if count != 1:
    raise SystemExit("transcript consumer dependency shape drifted")
path.write_text(text)
PY
python3 "$root/scripts/consumer_compile.py" "$transcript_consumer_root" bash -euo pipefail -s -- "$candidate" <<'SH'
  candidate=$1
  cjpm check
  cjpm build
  target/release/bin/main
  if ! grep -Fq "commitId = \"$candidate\"" cjpm.lock; then
    printf 'transcript consumer did not resolve candidate %s\n' "$candidate" >&2
    exit 1
  fi
SH

oros_commit=$(python3 scripts/check_oros.py)

mkdir -p dist
python3 scripts/check_api_compat.py --candidate-tag "v$version" --output dist/api-compatibility.json
python3 scripts/release_manifest.py \
  --output dist/release-manifest.json \
  --version "$version" \
  --source-commit "$candidate" \
  --oros-commit "$oros_commit" \
  --cjc-version "$(cjc -v 2>&1 | head -n 1)" \
  --cjpm-version "$(cjpm --version 2>&1 | head -n 1)" \
  "${smoke_args[@]}" \
  --api-compatibility dist/api-compatibility.json
(
  cd dist
  sha256sum api-compatibility.json release-manifest.json > SHA256SUMS
)

printf 'llm4cj release gate passed: %s at %s\n' "$version" "$candidate"
