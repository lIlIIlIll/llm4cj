#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
version=${1:-}
if [[ ! "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-rc[1-9][0-9]*)?$ ]]; then
  printf 'usage: scripts/tag_consumer_gate.sh <major.minor.patch[-rcN]>\n' >&2
  exit 2
fi

tag="v$version"
candidate=$(git -C "$root" rev-parse HEAD)
tag_commit=$(git -C "$root" rev-parse --verify "refs/tags/${tag}^{commit}")
if [[ "$tag_commit" != "$candidate" ]]; then
  printf '%s resolves to %s, expected candidate %s\n' "$tag" "$tag_commit" "$candidate" >&2
  exit 1
fi

consumer_root=$(mktemp -d -t llm4cj-tag-consumer.XXXXXX)
experimental_consumer_root=$(mktemp -d -t llm4cj-experimental-tag-consumer.XXXXXX)
transcript_consumer_root=$(mktemp -d -t llm4cj-transcript-tag-consumer.XXXXXX)
trap 'rm -rf -- "$consumer_root" "$experimental_consumer_root" "$transcript_consumer_root"' EXIT
cp -a "$root/support/external_consumer/." "$consumer_root/"
python3 - "$consumer_root/cjpm.toml" "$tag" <<'PY'
import pathlib, re, sys
path, tag = pathlib.Path(sys.argv[1]), sys.argv[2]
text = path.read_text()
text, count = re.subn(r'(llm4cj = \{ git = "[^"]+", tag = ")[^"]+(" \})', rf'\g<1>{tag}\2', text)
if count != 1:
    raise SystemExit("external consumer tag dependency shape drifted")
path.write_text(text)
PY

python3 "$root/scripts/consumer_compile.py" "$consumer_root" bash -euo pipefail -s -- "$candidate" "$tag" <<'SH'
  candidate=$1
  tag=$2
  cjpm clean
  cjpm check
  cjpm build
  cjpm test
  target/release/bin/main
  if grep -R -E '/home/|\.\./' cjpm.toml cjpm.lock src; then
    printf 'tag consumer contains a local path fallback\n' >&2
    exit 1
  fi
  if ! grep -Fq "commitId = \"$candidate\"" cjpm.lock; then
    printf 'tag consumer did not resolve %s to candidate %s\n' "$tag" "$candidate" >&2
    exit 1
  fi
SH

cp -a "$root/support/experimental_consumer/." "$experimental_consumer_root/"
python3 - "$experimental_consumer_root/cjpm.toml" "$tag" <<'PY'
import pathlib, re, sys
path, tag = pathlib.Path(sys.argv[1]), sys.argv[2]
text = path.read_text()
text, count = re.subn(r'(llm4cj = \{ git = "[^"]+", tag = ")[^"]+(" \})', rf'\g<1>{tag}\2', text)
if count != 1:
    raise SystemExit("experimental consumer tag dependency shape drifted")
path.write_text(text)
PY
python3 "$root/scripts/consumer_compile.py" "$experimental_consumer_root" bash -euo pipefail -s -- "$candidate" "$tag" <<'SH'
  candidate=$1
  tag=$2
  cjpm clean
  cjpm check
  cjpm build
  target/release/bin/main
  if ! grep -Fq "commitId = \"$candidate\"" cjpm.lock; then
    printf 'experimental tag consumer did not resolve %s to candidate %s\n' "$tag" "$candidate" >&2
    exit 1
  fi
SH

cp -a "$root/support/transcript_consumer/." "$transcript_consumer_root/"
python3 - "$transcript_consumer_root/cjpm.toml" "$tag" <<'PY'
import pathlib, re, sys
path, tag = pathlib.Path(sys.argv[1]), sys.argv[2]
text = path.read_text()
text, count = re.subn(r'(llm4cj = \{ git = "[^"]+", tag = ")[^"]+(" \})', rf'\g<1>{tag}\2', text)
if count != 1:
    raise SystemExit("transcript consumer tag dependency shape drifted")
path.write_text(text)
PY
python3 "$root/scripts/consumer_compile.py" "$transcript_consumer_root" bash -euo pipefail -s -- "$candidate" "$tag" <<'SH'
  candidate=$1
  tag=$2
  cjpm check
  cjpm build
  target/release/bin/main
  if ! grep -Fq "commitId = \"$candidate\"" cjpm.lock; then
    printf 'transcript tag consumer did not resolve %s to candidate %s\n' "$tag" "$candidate" >&2
    exit 1
  fi
SH

printf 'tag consumer gate passed: %s at %s\n' "$tag" "$candidate"
