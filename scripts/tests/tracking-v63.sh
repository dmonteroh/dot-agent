#!/usr/bin/env bash
set -eu
unset CDPATH
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/tracking-v63.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
fail() { echo "FAIL tracking-v63: $*" >&2; exit 1; }
root="$scratch/ignored node"
mkdir -p "$root/src"
bash "$repo/scripts/node.sh" init --preset software-development --mode ignore-all "$root" >/dev/null
contract="$root/.agent/rules/contract.md"
awk '/^## Quality bar/{q=1} q && /^## / && !/^## Quality bar/{q=0} q' "$contract" >"$root/.agent/rules/quality-bar.md"
awk '/^## Quality bar/{q=1} q && /^## / && !/^## Quality bar/{q=0} !q' "$contract" >"$scratch/contract"
sed 's/^\(- [A-Za-z][^:]*:\) <.*>$/\1 configured/' "$scratch/contract" >"$contract"
printf '#!/usr/bin/env bash\nprintf "1..1\\nok 1 - fixture\\n"\n' >"$root/.agent/scripts/checks.sh"
printf 'export const value = 1\n' >"$root/src/input.ts"
git -C "$root" init -q
git -C "$root" add .
git -C "$root" -c user.name=fixture -c user.email=fixture@local -c commit.gpgsign=false commit -qm fixture
verify="$root/.agent/scripts/verify.sh"
fresh_receipt() { bash "$verify" run test --root "$root" 2>"$scratch/verify.err" | cut -f2; }
receipt=$(fresh_receipt)
printf '# changed driver\n' >>"$root/.agent/scripts/checks.sh"
if bash "$verify" check "$receipt" --root "$root" >/dev/null 2>&1; then fail 'ignored driver change did not stale receipt'; fi
receipt=$(fresh_receipt)
printf 'TIMEOUT_SECONDS=40\n' >>"$root/.agent/scripts/verify.conf"
if bash "$verify" check "$receipt" --root "$root" >/dev/null 2>&1; then fail 'ignored configuration change did not stale receipt'; fi
receipt=$(fresh_receipt)
printf '\n- [2026-09-27] Preserve local boundaries.\n' >>"$root/.agent/rules/learned.md"
if bash "$verify" check "$receipt" --root "$root" >/dev/null 2>&1; then fail 'manual learned source was excluded'; fi
bash "$root/.agent/scripts/memory.sh" new --slug timezone --title Timezone --hook 'scheduling calls' --fact 'The project uses UTC.' "$root" >/dev/null
checkpoint() {
  bash "$root/.agent/scripts/checkpoint.sh" --node-only --tool test --area memory --verify n/a --summary 'Updated durable project context' "$root" >"$scratch/out" 2>"$scratch/err"
}
checkpoint || { cat "$scratch/err" >&2; fail 'ignored node write could not be logged'; }
checkpoint || fail 'ignored-node retry failed'
[ "$(grep -c '^- \[' "$root/.agent/session-log.md")" -eq 1 ] || fail 'ignored-node retry duplicated entry'
bash "$root/.agent/scripts/memory.sh" supersede --slug timezone --fact 'The project uses Europe/Helsinki.' --drop UTC "$root" >/dev/null
checkpoint || fail 'second ignored-node write failed'
grep -qxF 'DROPPED: memory/timezone.md no longer records UTC. Name each in your report as no longer true.' "$scratch/out" || fail 'checkpoint did not list the value a supersede dropped'
[ "$(grep -c '^- \[' "$root/.agent/session-log.md")" -eq 2 ] || fail 'second ignored-node write was skipped'
printf 'export const value = 2\n' >"$root/src/input.ts"
if checkpoint; then fail 'node-only mode skipped product review'; fi

non_git="$scratch/future git"
mkdir -p "$non_git"
bash "$repo/scripts/node.sh" init --preset domain-knowledge --mode track-all "$non_git" >/dev/null
# shellcheck source=../runtime.sh
. "$repo/scripts/runtime.sh"
state=$(da_state_dir "$non_git")
printf 'private receipt\n' >"$state/private"
git -C "$non_git" init -q
if git -C "$non_git" status --porcelain --untracked-files=all | grep -q '\.agent/\.state/'; then
  fail 'non-Git state became trackable after Git initialization'
fi
# A clone of a track-shared node works with nothing but what Git gave it.
for indexes in manual generated; do
  shared="$scratch/shared-$indexes" clone="$scratch/clone-$indexes"
  mkdir "$shared"
  bash "$repo/scripts/node.sh" init --preset software-development --mode track-shared --indexes "$indexes" --hooks none "$shared" >/dev/null
  # The allowlist nodes had before they shared their scripts.
  grep -vxF '!.agent/scripts/' "$shared/.gitignore" >"$scratch/old" && mv "$scratch/old" "$shared/.gitignore"
  # Git reads a Windows line ending in this file, so update must too.
  [ "$indexes" = manual ] || { awk '{ printf "%s\r\n", $0 }' "$shared/.gitignore" >"$scratch/old" && mv "$scratch/old" "$shared/.gitignore"; }
  bash "$repo/scripts/node.sh" update "$shared" >"$scratch/out"
  grep -q 'now shares .agent/scripts/' "$scratch/out" || fail "$indexes: update did not say the scripts are shared"
  bash "$repo/scripts/node.sh" update "$shared" >/dev/null
  [ "$(tr -d '\r' <"$shared/.gitignore" | grep -cxF '!.agent/scripts/')" -eq 1 ] || fail "$indexes: update did not add the scripts line once"
  git -C "$shared" init -q
  git -C "$shared" add .
  git -C "$shared" -c user.name=fixture -c user.email=fixture@local -c commit.gpgsign=false commit -qm fixture
  if git -C "$shared" ls-files | grep -Eq '^\.agent/(memory|session-log|archive|indexes|\.state)'; then fail "$indexes: a private file was shared"; fi
  git clone -q "$shared" "$clone"
  [ "$indexes" = manual ] || (cd "$clone" && bash .agent/scripts/index.sh ensure >/dev/null)
  (cd "$clone" && bash .agent/scripts/status.sh --load) >"$scratch/out" 2>&1 || fail "$indexes: a clone could not load the node"
  grep -q '^==== .agent/purpose.md ====' "$scratch/out" || fail "$indexes: a clone loaded no purpose"
  grep -q '^CLONE: not written in this checkout yet: memory.md session-log.md\.' "$scratch/out" || fail "$indexes: a clone did not explain its missing files"
  if grep -Eq '^REPAIR: (memory|session-log|rules/learned)' "$scratch/out"; then fail "$indexes: a clone reported its unwritten files as damage"; fi
  [ ! -e "$clone/.agent/memory.md" ] && [ ! -e "$clone/.agent/session-log.md" ] || fail "$indexes: loading wrote a file"
  bash "$clone/.agent/scripts/session-start.sh" --project "$clone" | grep -q 'session-start hook' || fail "$indexes: the hook stayed silent in a clone"
  git -C "$clone" worktree add -q "$clone-tree" -b tree
  bash "$clone-tree/.agent/scripts/memory.sh" new --slug zone --title Zone --hook calls --fact 'Calls use UTC.' "$clone-tree" >/dev/null
  [ -f "$clone/.agent/memory/zone.md" ] && cmp -s "$clone/.agent/memory.md" <(cat <(head -n 2 "$shared/.agent/memory.md") <(printf '%s\n' '- [Zone](memory/zone.md) — calls')) \
    || fail "$indexes: the first fact did not create the main checkout's index"
  bash "$clone/.agent/scripts/log.sh" --tool test --area docs --verify n/a --summary 'First entry' "$clone" >/dev/null || fail "$indexes: a clone could not log"
  head -n 2 "$clone/.agent/session-log.md" | cmp -s - "$shared/.agent/session-log.md" || fail "$indexes: the first entry did not create the log with its header"
  # An index that is gone while its facts remain is damage.
  rm "$clone/.agent/memory.md"
  bash "$clone/.agent/scripts/status.sh" "$clone" | grep -qx 'REPAIR: memory.md missing/empty' || fail "$indexes: a lost index was not reported"
done
printf 'tracking-v63: a usable shared clone, ignored inputs, node-only logging, and private state boundaries passed\n'
