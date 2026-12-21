#!/usr/bin/env bash
# Two index.sh ensure calls racing on one stale cache: one entry file, one
# complete live generation, a FRESH check afterwards, and a later sweep that
# removes the losing generation. Then a node that retires its only learned rule.
set -eu
unset CDPATH
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/index-v63.XXXXXX")
scratch=$(cd "$scratch" && pwd -P)
trap 'rm -rf "$scratch"' EXIT
fail() { echo "FAIL index-v63: $*" >&2; exit 1; }

n="$scratch/node"
mkdir -p "$n"
git -C "$n" init -q
bash "$repo/scripts/node.sh" init --preset software-development --mode track-all --indexes generated "$n" >/dev/null
idx="$n/.agent/scripts/index.sh"
mkdir -p "$n/.agent/docs"
printf '# Billing\n<!-- Read when: billing work -->\nBody.\n' >"$n/.agent/docs/billing.md"
bash "$idx" ensure --root "$n" >/dev/null 2>&1 || fail 'first ensure failed'
printf '# Extra rule\n\nA new rule makes the cache stale.\n' >"$n/.agent/rules/extra.md"
[ "$(bash "$idx" check --root "$n" 2>/dev/null)" = STALE ] || fail 'the edited cache does not read as STALE'

# Several rounds, because a single pair can finish one after the other.
for round in 1 2 3 4 5; do
  printf 'Round %s.\n' "$round" >>"$n/.agent/rules/extra.md"
  bash "$idx" ensure --root "$n" >"$scratch/a.out" 2>"$scratch/a.err" &
  a=$!
  bash "$idx" ensure --root "$n" >"$scratch/b.out" 2>"$scratch/b.err" &
  b=$!
  wait "$a" || fail "round $round: first concurrent ensure failed: $(cat "$scratch/a.err")"
  wait "$b" || fail "round $round: second concurrent ensure failed: $(cat "$scratch/b.err")"
  [ "$(cat "$scratch/a.out")" = "$n/.agent/indexes/current.md" ] || fail "round $round: first ensure printed $(cat "$scratch/a.out")"
  [ "$(cat "$scratch/b.out")" = "$n/.agent/indexes/current.md" ] || fail "round $round: second ensure printed $(cat "$scratch/b.out")"

  entries=$(find "$n/.agent/indexes" -maxdepth 1 \( -name 'current.md' -o -name '.entry.*' \) | wc -l | tr -d '[:space:]')
  [ "$entries" = 1 ] || fail "round $round: $entries entry files, temporary ones included"
  live=$(sed -n 2p "$n/.agent/indexes/current.md")
  case "$live" in gen.*) ;; *) fail "round $round: entry names no generation: $live" ;; esac
  [ -d "$n/.agent/indexes/$live" ] || fail "round $round: the live generation $live does not exist"
  while IFS= read -r page; do
    [ -s "$n/$page" ] || fail "round $round: the entry lists $page, which is missing or empty"
  done < <(sed -n 's/^READ: //p' "$n/.agent/indexes/current.md")
  grep -rqF "Round $round." "$n/.agent/indexes/$live" || fail "round $round: the live generation misses the round's own edit"
  [ "$(bash "$idx" check --root "$n" 2>/dev/null)" = FRESH ] || fail "round $round: check is not FRESH after the race"
done

# The losers are younger than the sweep age, so they stay until an ensure
# past that age removes everything but the live and the replaced generation.
printf 'Final.\n' >>"$n/.agent/rules/extra.md"
INDEX_CLEANUP_AGE_SECONDS=0 bash "$idx" ensure --root "$n" >/dev/null 2>&1 || fail 'sweeping ensure failed'
gens=$(find "$n/.agent/indexes" -maxdepth 1 -type d -name 'gen.*' | wc -l | tr -d '[:space:]')
[ "$gens" -le 2 ] || fail "$gens generations remain after a sweep at age 0"
[ "$(bash "$idx" check --root "$n" 2>/dev/null)" = FRESH ] || fail 'check is not FRESH after the sweep'

# A retired rule stops binding, the last one included.
aggregate="$n/.agent/rules/learned.md"
records="$n/.agent/rules/learned"
add_rule() { # rule text: sets $rule and $version
  printf -- '- [2026-01-01] %s\n' "$1" | bash "$n/.agent/scripts/learn.sh" new --file - "$n" >"$scratch/new.out" 2>"$scratch/new.err" || fail "the rule was not written: $(cat "$scratch/new.err")"
  IFS=$'\t' read -r _ rule version <"$scratch/new.out"
  grep -qF "$1" "$aggregate" || fail "the written rule did not reach rules/learned.md: $1"
}
gone() { # rule text, how it left
  ! grep -qF "$1" "$aggregate" || fail "rules/learned.md keeps the last rule after $2"
  live=$(sed -n 2p "$n/.agent/indexes/current.md")
  ! grep -rqF "$1" "$n/.agent/indexes/$live" || fail "the live index keeps the last rule after $2"
  [ "$(bash "$idx" check --root "$n" 2>/dev/null)" = FRESH ] || fail "check is not FRESH after $2"
}
add_rule 'Paint the kerb before launch.'
bash "$n/.agent/scripts/learn.sh" retire "$rule" --expected "$version" --enforced-by .agent/rules/contract.md "$n" >/dev/null 2>"$scratch/retire.err" || fail 'the rule was not retired'
# Whoever removes a secret has to find every copy of it.
while IFS= read -r copy; do
  grep -qF "${copy##*/}" "$scratch/retire.err" || fail "retire left a copy it did not name: $copy"
done < <(grep -rlF 'Paint the kerb' "$n/.agent/archive")
gone 'Paint the kerb' 'it was retired'

# A pull that removes the last record removes its directory too, because Git
# tracks no empty directory. The next rule still has somewhere to go.
add_rule 'Sweep the yard on Fridays.'
# ensure cannot tell a pulled retirement from lost records, so it clears the
# rules only after it has archived them.
rm "$records/$rule.md" && rmdir "$records"
mv "$n/.agent/archive" "$scratch/archive" && : >"$n/.agent/archive"
! bash "$idx" ensure --root "$n" >/dev/null 2>&1 || fail 'ensure cleared the rules with no room for a copy'
grep -qF 'Sweep the yard' "$aggregate" || fail 'a refused ensure still cleared rules/learned.md'
rm "$n/.agent/archive" && mv "$scratch/archive" "$n/.agent/archive"
cp "$aggregate" "$scratch/aggregate"
bash "$idx" ensure --root "$n" >/dev/null 2>"$scratch/ensure.err" || fail 'ensure failed without a record directory'
gone 'Sweep the yard' 'Git removed its directory'
kept=$(sed -n 's/.*kept a copy at \([^ ]*\.md\)\..*/\1/p' "$scratch/ensure.err")
[ -n "$kept" ] && cmp -s "$scratch/aggregate" "$n/$kept" || fail 'ensure did not archive the rules it cleared, or did not name the copy'
add_rule 'Label every crate.'

# Back in manual mode, learned.md is the source, generated marker and all. Only
# the manifest's own line sets the mode, not an example further down.
sed 's/^  indexes: generated/  indexes: manual/' "$n/.agent/purpose.md" >"$scratch/purpose" && printf '\n  indexes: generated\n' >>"$scratch/purpose" && cp "$scratch/purpose" "$n/.agent/purpose.md"
rm "$records/$rule.md"
bash "$idx" ensure --root "$n" >/dev/null 2>&1 || fail 'ensure failed in manual mode'
grep -qF 'Label every crate.' "$aggregate" || fail 'ensure erased the rules of a node in manual mode'

echo "ok index-v63"
