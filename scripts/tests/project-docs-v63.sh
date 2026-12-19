#!/usr/bin/env bash
# The project's own Markdown: topic search and lookup find it with no setup,
# read only what Git tracks in the checkout they were asked about, and keep it
# from crowding out the node.
set -uo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/project-docs-v63.XXXXXX") || exit 1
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
route() { bash .agent/scripts/docs.sh route --query "$@" 2>&1; }
rows() { grep -E '^(PROJECT|TOPIC|FACT): ' || true; }

project="$tmp/a project"
mkdir -p "$project/docs/archive" "$project/.hidden" "$project/node_modules/x"
bash "$repo/scripts/node.sh" init --preset software-development --mode track-shared --indexes manual --hooks none "$project" >/dev/null 2>&1
g init -q "$project"
cd "$project" || exit 1
printf '# Recovery\n\nGeneral notes.\n\n## Chargeback replay\nThe replay window is six hours.\n' >docs/recovery.md
for file in docs/archive/a.md .hidden/b.md node_modules/x/c.md CHANGELOG.md docs/untracked.md docs/notes.txt; do echo 'quokka marsupial' >"$file"; done
echo 'quokka marsupial' >"$tmp/outside.md"
ln -s "$tmp/outside.md" docs/link.md
bash .agent/scripts/docs.sh new --name payments --read-when "touching payments" >/dev/null
g add -A
g add -f docs .hidden node_modules CHANGELOG.md
g rm -q --cached docs/untracked.md
g commit -qm project
g clone -q "$project" "$tmp/clone"
bash .agent/scripts/memory.sh new --slug chargeback-replay --title 'Chargeback replay' --hook 'the zebra setting' --fact 'The chargeback replay window is 24 hours.' >/dev/null

wanted='PROJECT: docs/recovery.md:5 | Chargeback replay
FACT: memory/chargeback-replay.md'
check 'a project doc is found at its section with no setup' test "$(route 'chargeback replay' | rows)" = "$wanted"
check 'a clone finds it without the private fact' test "$(cd "$tmp/clone" && route 'chargeback replay' | rows)" = "${wanted%%$'\n'*}"
check 'untracked, linked, hidden, archived and vendored files and changelogs stay out' test -z "$(route 'quokka marsupial' | rows)"
check 'a section that holds one of three words is not a match' test -z "$(route 'recovery quokka wombat' | rows)"
rule='If a FACT disagrees with a PROJECT file, go by the file unless the code says otherwise, and report the difference.'
check 'the overview says which answer holds only when both kinds are listed' \
  test "$(route 'chargeback replay' | grep -cxF "$rule")$(route zebra | grep -cF 'If a FACT')$(route 'general notes' | grep -cF 'If a FACT')" = 100
# No file can be written under this limit, as in a read-only sandbox.
check 'topic search works where nothing can be written' test "$(ulimit -f 0; route 'chargeback replay' | rows)" = "$wanted"
g worktree add -q -b other "$tmp/a worktree"
printf '# Recovery\n\nThe chargeback replay window is two hours.\n' >"$tmp/a worktree/docs/recovery.md"
# The worktree has no private files, so the fact comes from the main checkout.
check 'a linked worktree searches its own project docs beside the shared facts' \
  test "$(route 'chargeback replay' "$tmp/a worktree" | rows)" = "${wanted/recovery.md:5 | Chargeback replay/recovery.md:1 | Recovery}"
check 'lookup in a linked worktree reads its own project docs beside the shared facts' \
  test "$(bash .agent/scripts/memory.sh lookup --query 'chargeback replay' "$tmp/a worktree" 2>/dev/null | cut -f2 | tail -n 2 | tr '\n' ' ')" = '.agent/memory/chargeback-replay.md docs/recovery.md:1 '

row="project	docs/recovery.md:5	$(git hash-object docs/recovery.md)	Chargeback replay"
check 'lookup lists a matching project doc after the node, outside its limit' \
  test "$(bash .agent/scripts/memory.sh lookup --query 'chargeback replay' --limit 1 2>/dev/null | cut -f1 | tr '\n' ' ')$(bash .agent/scripts/memory.sh lookup --query 'chargeback replay' 2>/dev/null | tail -n 1)" = "exact project $row"

for i in $(seq 1 60); do
  printf '# Chargeback replay größe %s\n' "$i" >"docs/$(printf 'größe%.0s' 1 2 3 4 5 6 7 8 9 10)-$i.md"
done
g add -A
out=$(route 'chargeback replay größe')
check 'many matching project docs take three rows, say how many more match, and fit the budget' \
  test "$(($(printf '%s\n' "$out" | wc -c) <= 4000)) $(printf '%s\n' "$out" | grep -c '^PROJECT: ') $(printf '%s\n' "$out" | grep -c '^58 more project docs match')" = '1 3 1'

printf '1..%d\n' "$n"
[ "$failed" -eq 0 ]
