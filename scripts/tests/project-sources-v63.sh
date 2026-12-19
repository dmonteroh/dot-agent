#!/usr/bin/env bash
# Project Markdown an area guide opens with a "Project source" link: search
# and lookup find it, open nothing else, name each link they cannot use, and
# read the checkout they were asked about.
set -uo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/project-sources-v63.XXXXXX") || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
n=0
failed=0
check() { # name, then a command that must succeed
  n=$((n + 1))
  local name=$1
  shift
  if "$@"; then echo "ok $n - $name"; else echo "not ok $n - $name"; failed=1; fi
}
g() { git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }
route() { bash .agent/scripts/docs.sh route --query "$@" 2>"$tmp/err"; }
route_bare() { bash .agent/scripts/docs.sh route --query "$@" 2>&1; }
lookup() { bash .agent/scripts/memory.sh lookup --query "$@" 2>"$tmp/err"; }
rows() { grep -E '^(PROJECT|TOPIC|FACT): ' || true; }

for indexes in manual generated; do
  project="$tmp/a project $indexes"
  mkdir -p "$project/docs/deep"
  bash "$repo/scripts/node.sh" init --preset software-development --mode track-shared --indexes "$indexes" --hooks none "$project" >/dev/null 2>&1
  g init -q "$project"
  cd "$project" || exit 1
  printf '# Recovery\n\n## Chargeback replay\nThe replay window is six hours.\nSee [more](nested.md).\n' >docs/recovery.md
  for name in nested fenced commented ordinary untracked; do echo "hidden$name" >"docs/$name.md"; done
  echo hiddenoutside >"$tmp/outside.md"
  ln -sf "$tmp/outside.md" docs/link.md
  for name in payments billing; do bash .agent/scripts/docs.sh new --name "$name" --read-when "touching $name" >/dev/null; done
  cat >>.agent/docs/payments.md <<'DOC'

- Project source code lives in many folders
- Project source [Payment recovery](../../docs/recovery.md)
- [Ordinary](../../docs/ordinary.md)
<!--
- Project source [Commented](../../docs/commented.md)
-->
```
- Project source [Fenced](../../docs/fenced.md)
```
DOC
  echo '- Project source [Same file](../../docs/deep/../recovery.md)' >>.agent/docs/billing.md
  bash .agent/scripts/docs.sh sync >/dev/null
  g add -A
  g rm -q --cached docs/untracked.md
  g commit -qm project
  g clone -q "$project" "$tmp/clone $indexes"
  bash .agent/scripts/memory.sh new --slug chargeback-replay --title 'Chargeback replay' --hook 'the zebra setting' --fact 'The chargeback replay window is 24 hours.' >/dev/null

  # The project file leads an equal private fact, once, at its section.
  wanted='PROJECT: docs/recovery.md:3 | Chargeback replay
FACT: memory/chargeback-replay.md'
  check "$indexes: a word found only in a project source leads to its section" test "$(route 'chargeback replay' | rows)" = "$wanted"
  rule='If a FACT disagrees with a PROJECT file, the file is the project'"'"'s answer. Use it and report the difference.'
  check "$indexes: the overview says which answer holds only when both kinds are listed" \
    test "$(route 'chargeback replay' | grep -cxF "$rule")$(route 24 | grep -cF 'If a FACT')$(route 'six hours' "$tmp/clone $indexes" | grep -cF 'If a FACT')" = 100
  hidden=$(for name in nested fenced commented ordinary untracked outside; do route "hidden$name" | rows; done)
  check "$indexes: only a Project source link of its own opens a file" test -z "$hidden"
  check "$indexes: a clone finds the project source without the private fact" \
    test "$(cd "$tmp/clone $indexes" && route 'chargeback replay' | rows)" = "${wanted%%$'\n'*}"
  best=$(lookup 'chargeback replay' --project --limit 1 | cut -f1,2)
  all=$(lookup 'chargeback replay' --project | cut -f2 | tr '\n' ' ')
  check "$indexes: a project lookup puts the project file before an equal private fact" \
    test "$best|$all" = "exact	docs/recovery.md|docs/recovery.md .agent/memory/chargeback-replay.md "
  check "$indexes: a match in the index alone leads to its fact and version" \
    test "$(lookup zebra --project)" = "exact	.agent/memory/chargeback-replay.md	$(git hash-object .agent/memory/chargeback-replay.md)	- [Chargeback replay](memory/chargeback-replay.md) — the zebra setting"
  # No file can be written under this limit, as in a read-only sandbox.
  check "$indexes: topic search works where nothing can be written" \
    test "$(ulimit -f 0; route_bare 'chargeback replay' | rows)" = "$wanted"
  g worktree add -q -b "w-$indexes" "$tmp/worktree $indexes"
  printf '# Recovery\n\nThe replay window is twonewhours.\n' >"$tmp/worktree $indexes/docs/recovery.md"
  check "$indexes: a linked worktree searches its own project files" \
    test "$(route twonewhours "$tmp/worktree $indexes" | rows)$(route twonewhours | rows)" = 'PROJECT: docs/recovery.md:3'
done

# Each link that cannot be used is named, and the good one still answers.
cp .agent/docs/billing.md "$tmp/billing.md"
first=$(($(wc -l <.agent/docs/billing.md) + 1))
cat >>.agent/docs/billing.md <<'DOC'
- Project source [Link](../../docs/link.md)
- Project source [Outside](../../../outside.md)
- Project source [Gone](../../docs/gone.md)
- Project source [Untracked](../../docs/untracked.md)
- Project source [Absolute](/docs/recovery.md)
- Project source [Remote](https://example.invalid/a.md)
- Project source [Node](../purpose.md)
- Project source [Trailing](../../docs/nested.md) words
DOC
out=$(route 'chargeback replay' | rows)
named=0
for line in $(seq "$first" $((first + 7))); do ! grep -qF "docs/billing.md:$line " "$tmp/err" || named=$((named + 1)); done
check 'every unusable link is named by guide and line, and the rest still answer' test "$named ${out%%$'\n'*}" = '8 PROJECT: docs/recovery.md:3 | Chargeback replay'
lookup 'chargeback replay' --project >"$tmp/out"
check 'a project lookup that cannot read every source says so and fails' \
  test "$? $(head -n 1 "$tmp/out" | cut -f2)" = '1 docs/recovery.md'
cp "$tmp/billing.md" .agent/docs/billing.md

# Many sources stay inside the overview's budget.
for i in $(seq 1 60); do
  file="docs/$(printf 'größe%.0s' 1 2 3 4 5 6 7 8 9 10)-$i.md"
  printf '## Chargeback replay größe %s\n' "$i" >"$file"
  echo "- Project source [Many $i](../../$file)" >>.agent/docs/billing.md
done
g add -A
out=$(route 'chargeback replay')
check 'many project sources keep the overview in its budget and say what was left out' \
  test "$(($(printf '%s\n' "$out" | wc -c) <= 4000)) $(printf '%s\n' "$out" | grep -c '^PROJECT: ') $(printf '%s\n' "$out" | grep -c 'project sources omitted')" = '1 6 1'

printf '1..%d\n' "$n"
[ "$failed" -eq 0 ]
