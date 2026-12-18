#!/usr/bin/env bash
# Usage: bash evals/discovery.sh <trusted-commit> [manual|generated]
set -euo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
ref=$(git -C "$repo" rev-parse --verify --end-of-options "${1:?pass a trusted commit}^{commit}")
mode=${2:-generated}
tmp=$(mktemp -d "${TMPDIR:-/tmp}/discovery.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
node="$tmp/service"
"$repo/evals/fixtures.sh" ts-service-with-doc "$node" --corpus-ref "$ref" --indexes "$mode" >"$tmp/build"
cd "$node"
for name in accounts billing clients invoices orders payments refunds; do
  bash .agent/scripts/docs.sh new --name "$name" --read-when "maintaining $name" >/dev/null
  printf '\n## Common questions\nAsk a maintainer.\n' >>".agent/docs/$name.md"
done
bash .agent/scripts/docs.sh sync >/dev/null
bash .agent/scripts/memory.sh new --slug incident-language --title Language --hook "incident updates" --fact "Use Spanish." >/dev/null
bash .agent/scripts/memory.sh supersede --slug incident-language --fact "Use Finnish." >/dev/null
if [ "$mode" = generated ]; then bash .agent/scripts/index.sh ensure >/dev/null; fi

printf 'revision\tmode\tquery\texpected\trank\tunrelated\tbytes\n'
failed=0
while IFS='|' read -r expected query; do
  bash .agent/scripts/docs.sh route --query "$query" >"$tmp/result"
  bytes=$(wc -c <"$tmp/result" | tr -d ' ')
  read -r rank unrelated < <(awk -v expected="$expected" '
    /^(TOPIC|FACT): / {
      count++
      sub(/:[0-9]+$/, "", $2)
      if ($2 == expected) rank = count
      else unrelated++
    }
    END { print rank+0, unrelated+0 }
  ' "$tmp/result")
  printf '%s\t%s\t%s\t%s\t%d\t%d\t%d\n' "$ref" "$mode" "$query" "$expected" "$rank" "$unrelated" "$bytes"
  if [ "$expected" = none ]; then want=0; else want=1; fi
  if [ "$rank" != "$want" ] || [ "$unrelated" != 0 ] || [ "$bytes" -gt 4000 ]; then failed=1; fi
done <<'CASES'
docs/refunds.md|How do we get a refund?
docs/deploy.md|production release
docs/deploy.md|build deployment production release
docs/deploy.md|docs/deploy.md
memory/incident-language.md|Finnish
none|Spanish
none|ok thanks do it now
none|How do we rotate a certificate?
CASES
exit "$failed"
