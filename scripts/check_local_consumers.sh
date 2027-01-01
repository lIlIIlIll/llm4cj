#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d -t llm4cj-local-consumers.XXXXXX)
trap 'rm -rf -- "$work"' EXIT

for consumer in external_consumer experimental_consumer transcript_consumer; do
  target="$work/$consumer"
  cp -a "$root/support/$consumer/." "$target/"
  python3 "$root/scripts/bind_consumer.py" "$target/cjpm.toml" path "$root"
  python3 "$root/scripts/consumer_compile.py" "$target" bash -eu -c '
    cjpm check
    if [ -n "${LLM4CJ_CONSUMER_COMPILE_OPTION:-}" ]; then
      cjpm build -V
    else
      cjpm build
    fi
    target/release/bin/main
  '
done

printf 'stable, experimental and transcript local consumers passed\n'
