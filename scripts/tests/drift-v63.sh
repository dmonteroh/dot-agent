#!/usr/bin/env bash
# shellcheck disable=SC2034

set -uo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/../.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/drift-v63-test.XXXXXX") || exit 1
tmp=$(cd "$tmp" && pwd -P)
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT HUP INT TERM
# The non-git cases must not find a repository above the scratch directory.
export GIT_CEILING_DIRECTORIES="$tmp"

passes=0
failures=0
pass() { printf 'ok - %s\n' "$1"; passes=$((passes + 1)); }
fail() { printf 'not ok - %s\n' "$1"; failures=$((failures + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

proj="$tmp/proj"
mkdir -p "$proj"
bash "$repo_root/scripts/node.sh" init --preset software-development --mode track-all \
  --indexes generated --hooks none "$proj" >/dev/null 2>&1
DOCS="$proj/.agent/scripts/docs.sh"
LINKS="$proj/.agent/scripts/links.sh"
STATUS="$proj/.agent/scripts/status.sh"
g() { git -C "$proj" "$@"; }
commit() { g add -A && g commit -qm "$1"; }

g init -q
g config user.email test@example.invalid
g config user.name test
mkdir -p "$proj/src/util"
printf 'export const client = 1;\n' >"$proj/src/client.ts"
printf 'export const other = 1;\n' >"$proj/src/other.ts"
printf 'export const helper = 1;\n' >"$proj/src/util/helper.ts"
commit base
base=$(g rev-parse --short HEAD)

"$DOCS" new --name payments --read-when "touching payments" "$proj" >/dev/null 2>&1
pay="$proj/.agent/docs/payments.md"
check "docs.sh new stamps the doc at HEAD on the line after its Read when header" \
  '[ "$(sed -n 1p "$pay")" = "<!-- Read when: touching payments -->" ] && [ "$(sed -n 2p "$pay")" = "<!-- Checked: $base -->" ] && [ "$(sed -n 3p "$pay")" = "# Payments" ]'

cat >>"$pay" <<'EOF'

## Flow
The client lives in `src/client.ts:12`, helpers under [util](../../src/util/).
`src/other.ts` holds the rest. Routing: `docs/architecture.md`. All of it is in `src`.
EOF
printf '%s\n' '<!-- Read when: legacy billing -->' '# Legacy' '' '```' 'Calls `src/client.ts` directly.' '```' 'Lives in `src`.' >"$proj/.agent/docs/legacy.md"
"$DOCS" sync --name payments "$proj" >/dev/null 2>&1
"$DOCS" sync --name legacy "$proj" >/dev/null 2>&1
check "docs.sh sync keeps the stamp and the hook" \
  '[ "$(sed -n 2p "$pay")" = "<!-- Checked: $base -->" ] && grep -qF -- "- **Read when:** touching payments" "$proj/.agent/docs/architecture.md" && grep -qF -- "- **Sections:** Flow" "$proj/.agent/docs/architecture.md"'
"$DOCS" rehook --name payments --read-when "touching payments or refunds" "$proj" >/dev/null 2>&1
check "docs.sh rehook rewrites the hook and keeps the stamp" \
  '[ "$(sed -n 1p "$pay")" = "<!-- Read when: touching payments or refunds -->" ] && [ "$(sed -n 2p "$pay")" = "<!-- Checked: $base -->" ]'
status_out=$("$STATUS" "$proj" 2>&1)
check "status.sh routing and INDEX checks read a stamped doc cleanly" \
  '[ -n "$status_out" ] && ! printf "%s\n" "$status_out" | grep -q "^INDEX:"'
bash "$proj/.agent/scripts/index.sh" ensure --root "$proj" >/dev/null 2>&1
check "index.sh takes the hook and title of a stamped doc" \
  'grep -rqF -- "- Payments | touching payments or refunds | READ: .agent/docs/payments.md" "$proj/.agent/indexes"'
commit docs

out=$("$LINKS" "$proj" 2>&1)
rc=$?
check "untouched cited paths produce no STALE line" \
  '[ "$rc" -eq 0 ] && ! printf "%s\n" "$out" | grep -q "^STALE:"'
check "the drift summary counts stamped and unstamped docs" \
  'printf "%s\n" "$out" | grep -qF "drift check — 1 stamped docs, 1 unstamped, no cited project path changed"'
check "the stamp comment is not read as a citation" \
  '! printf "%s\n" "$out" | grep -qE "^BROKEN: \.agent/docs/|Checked"'

printf 'export const client = 2;\n' >"$proj/src/client.ts"
commit "client change"
out=$("$LINKS" "$proj" 2>&1)
rc=$?
check "a commit touching a cited file after the stamp is a STALE line" \
  '[ "$rc" -eq 0 ] && printf "%s\n" "$out" | grep -qxF "STALE: docs/payments.md cites src/client.ts, changed in 1 commit since checked at $base"'
check "a bare word naming a directory is not a cited directory" \
  '! printf "%s\n" "$out" | grep -qF "cites src/,"'
check "an unstamped doc citing the same file has no finding" \
  '! printf "%s\n" "$out" | grep -qF "docs/legacy.md"'
check "a cited file no commit touched stays quiet" \
  '! printf "%s\n" "$out" | grep -qF "cites src/other.ts"'

discovery="$tmp/topic"
mkdir -p "$discovery/.agent/docs/area" "$discovery/.agent/docs/references" "$discovery/.agent/memory"
printf '%s\n' '<!-- Read when: processing orders -->' '# Orders' '## Retry limits' 'Idempotency matters.' >"$discovery/.agent/docs/area/orders.md"
printf '%s\n' '<!-- Read when: ANY server work -->' '# Inventory' >"$discovery/.agent/docs/catalog.md"
printf '%s\n' '<!-- Read when: printing labels -->' '# Shipping' >"$discovery/.agent/docs/ship.md"
printf '%s\n' 'Idempotency reference' >"$discovery/.agent/docs/references/deep.md"
printf '%s\n' 'Idempotency preference' >"$discovery/.agent/memory/vendor.md"
topic=$("$DOCS" route "$discovery" --query "IDEMPOTENCY" 2>&1)
check "topic routing points into a section and a fact without spilling bodies or references" \
  'grep -qF "docs/area/orders.md:3 | processing orders | Retry limits" <<<"$topic" && grep -qF "memory/vendor.md" <<<"$topic" && ! grep -Eq "deep.md|preference|matters|printing labels" <<<"$topic"'
topic=$("$DOCS" route "$discovery" --query "unknown" 2>&1)
check "a topic miss exposes catalogs, other names and the full routing fallback" \
  'grep -qF "docs/catalog.md | ANY server work" <<<"$topic" && grep -qF "ship.md" <<<"$topic" && grep -qF "architecture.md" <<<"$topic"'

printf '%s\n' '~~~' '<!-- Read when: example -->' '## Example' '~~~' >>"$discovery/.agent/docs/catalog.md"
topic=$("$DOCS" route "$discovery" --query "unrelated" 2>&1)
check "a fenced example cannot replace a catalog hook" 'grep -qF "CATALOG: docs/catalog.md | ANY server work" <<<"$topic"'
for number in {1..120}; do
  printf '%s\n' '## Retry' >"$discovery/.agent/docs/another-long-document-name-$number.md"
done
topic=$("$DOCS" route "$discovery" --query "retry" 2>&1)
check "a large overview directs the reader to omitted names within the discovery budget" \
  '[ "${#topic}" -le 4000 ] && grep -qF "omitted" <<<"$topic" && grep -qF "architecture.md" <<<"$topic"'

ranked="$tmp/ranked"
mkdir -p "$ranked/.agent/docs" "$ranked/.agent/memory"
printf 'Use Finnish.\n' >"$ranked/.agent/memory/incident-language.md"
topic=$("$DOCS" route "$ranked" --query "incident language")
check "a fact-only project opens the fact without suggesting a missing routing table" \
  'grep -qF "FACT: memory/incident-language.md" <<<"$topic" && ! grep -q "architecture.md" <<<"$topic"'
topic=$("$DOCS" route "$ranked" --query "unknown")
check "a project without area docs falls back to memory on a miss" \
  'grep -qF "memory.md" <<<"$topic" && ! grep -q "architecture.md" <<<"$topic"'
for name in accounts billing clients invoices orders payments refunds; do
  printf '<!-- Read when: maintaining %s -->\n# %s\n## Common questions\nAsk a maintainer.\n' "$name" "$name" >"$ranked/.agent/docs/$name.md"
done
printf '<!-- Read when: shipping a release -->\n# Deploy\n## Release\n' >"$ranked/.agent/docs/deploy.md"
topic=$("$DOCS" route "$ranked" --query "How do we get a refund?")
check "filler and sentence punctuation cannot bury the refund guide" \
  '[ "$(grep -c "^TOPIC:" <<<"$topic")" = 1 ] && grep -qF "docs/refunds.md:2" <<<"$topic" && grep -qF ".agent/" <<<"$topic"'
topic=$("$DOCS" route "$ranked" --query "refunded deploys")
check "a word finds the guide that uses it with another ending" \
  '[ "$(grep "^TOPIC:" <<<"$topic" | cut -d: -f2 | sort | tr -d "\n")" = " docs/deploy.md docs/refunds.md" ]'
topic=$("$DOCS" route "$ranked" --query "ok thanks do it now")
check "a trivial query cannot match the docs directory" \
  '! grep -q "^TOPIC:" <<<"$topic" && grep -q "architecture.md" <<<"$topic"'
printf '# Build\n## CI\nGo C++ --dry-run src/build.sh GET\n' >"$ranked/.agent/docs/toolchain.md"
printf '# Social cargo\n' >"$ranked/.agent/docs/social.md"
for query in Go CI 'C++?' --dry-run 'src/build.sh,' GET "'Build'" docs/toolchain.md .agent/docs/toolchain.md; do
  topic=$("$DOCS" route "$ranked" --query "$query" 2>&1)
  check "explicit technical term $query survives without unrelated hits" \
    '[ "$(grep -c "^TOPIC:" <<<"$topic")" = 1 ] && grep -qF "docs/toolchain.md" <<<"$topic"'
done
for number in {1..120}; do
  printf 'Audit uses a separate queue.\n' >"$ranked/.agent/memory/account-retention-exception-$number.md"
done
printf 'Private incident content.\n' >"$ranked/.agent/memory/z-audit-incident-language.md"
topic=$("$DOCS" route "$ranked" --query "memory/z-audit-incident-language.md")
check "a qualified fact path matches the requested file" \
  'grep -qxF "FACT: memory/z-audit-incident-language.md" <<<"$topic"'
topic=$("$DOCS" route "$ranked" --query "audit incident language")
check "the best matching fact survives budget pressure ahead of weaker paths" \
  '[ "$(grep "^FACT:" <<<"$topic" | head -1)" = "FACT: memory/z-audit-incident-language.md" ] && grep -q "facts omitted" <<<"$topic" && [ "${#topic}" -le 4000 ]'
explained=$("$DOCS" route "$ranked" --query "audit audit incident language" --explain 2>"$tmp/why")
check "explanations count distinct terms once without changing results or disclosing bodies" \
  '[ "$explained" = "$topic" ] && grep -qF "memory/z-audit-incident-language.md score=9 path=3" "$tmp/why" && grep -qF "facts omitted" "$tmp/why" && ! grep -Eq "Private|separate queue" "$tmp/why"'

# docs.sh route names the routed docs citing a path, stamped or not, a cited
# path in fenced code included, as the drift check reads them.
client_routes='ROUTE: docs/legacy.md | legacy billing | src/client.ts
ROUTE: docs/payments.md | touching payments or refunds | src/client.ts'
check "docs.sh route lists every routed doc citing a path, and none for an uncited one" \
  '[ "$("$DOCS" route "$proj" --paths src/client.ts 2>&1)" = "$client_routes" ] && [ -z "$("$DOCS" route "$proj" --paths src/nowhere.ts 2>&1)" ]'
check "docs.sh route matches a path under a cited directory, not under a bare word" \
  '[ "$("$DOCS" route "$proj" --paths src/util/helper.ts 2>&1)" = "ROUTE: docs/payments.md | touching payments or refunds | src/util/" ]'
check "docs.sh route --base looks up the paths changed since the ref" \
  '[ "$("$DOCS" route "$proj" --base HEAD~1 2>&1)" = "$client_routes" ]'
review_out=$(bash "$proj/.agent/scripts/review.sh" --root "$proj" --base HEAD~1 2>&1)
check "review.sh names each routed doc citing a changed path" \
  'printf "%s\n" "$review_out" | grep -qxF "REVIEW: DOC_ROUTE .agent/docs/payments.md cites src/client.ts, which this change touches; re-read it, and update it only where the change makes it wrong" && [ "$(printf "%s\n" "$review_out" | grep -c "DOC_ROUTE")" -eq 2 ]'
git -C "$proj" mv src/client.ts src/renamed.ts
check "docs.sh route --base keeps a renamed file's old path" \
  '[ "$("$DOCS" route "$proj" --base HEAD 2>&1)" = "$client_routes" ]'
git -C "$proj" mv src/renamed.ts src/client.ts

printf 'export const helper = 2;\n' >"$proj/src/util/helper.ts"
printf 'export const client = 3;\n' >"$proj/src/client.ts"
commit "util change"
out=$("$LINKS" "$proj" 2>&1)
check "a cited directory counts commits under it, and counts accumulate" \
  'printf "%s\n" "$out" | grep -qxF "STALE: docs/payments.md cites src/util/, changed in 1 commit since checked at $base" && printf "%s\n" "$out" | grep -qxF "STALE: docs/payments.md cites src/client.ts, changed in 2 commits since checked at $base"'

printf 'export const other = 2;\n' >"$proj/src/other.ts"
printf '%s\n' 'Other now exports two.' >>"$pay"
commit "other and doc together"
out=$("$LINKS" "$proj" 2>&1)
check "a commit that also changes the doc is not counted against it" \
  '! printf "%s\n" "$out" | grep -qF "cites src/other.ts"'

mkdir -p "$proj/.agent/docs/payments/references"
printf '# Codes\n' >"$proj/.agent/docs/payments/references/codes.md"
printf 'See [queues](docs/payments/queues.md).\n' >>"$pay"
out=$("$LINKS" "$proj" 2>&1)
check "ORPHAN and BROKEN still report beside the drift pass" \
  'printf "%s\n" "$out" | grep -qF "ORPHAN: docs/payments/references/codes.md" && printf "%s\n" "$out" | grep -qF "BROKEN: .agent/docs/payments.md cites docs/payments/queues.md"'
rm -rf "$proj/.agent/docs/payments"
sed '$d' "$pay" >"$pay.tmp" && mv "$pay.tmp" "$pay"

before="$tmp/payments.before"
cp "$pay" "$before"
check_out=$("$DOCS" check --name payments "$proj" 2>&1)
check_rc=$?
head_now=$(g rev-parse --short HEAD)
check "docs.sh check replaces the stamp with HEAD" \
  '[ "$check_rc" -eq 0 ] && [ "$(sed -n 2p "$pay")" = "<!-- Checked: $head_now -->" ] && printf "%s" "$check_out" | grep -qF "checked at $head_now"'
check "docs.sh check leaves the rest of the doc byte-identical" \
  '{ head -n 1 "$pay"; tail -n +3 "$pay"; } | cmp -s - <({ head -n 1 "$before"; tail -n +3 "$before"; })'
out=$("$LINKS" "$proj" 2>&1)
check "a restamped doc has no STALE line" \
  '! printf "%s\n" "$out" | grep -q "^STALE:"'

printf 'export const gone = 1;\n' >"$proj/src/gone.ts"
printf '%s\n' 'Retries live in `src/gone.ts`, never in `src/never-existed.ts`.' >>"$pay"
commit "cite gone"
"$DOCS" check --name payments "$proj" >/dev/null 2>&1
commit "restamp payments"
gone_stamp=$(sed -n 2p "$pay" | sed 's/^<!-- Checked: \(.*\) -->$/\1/')
g mv src/gone.ts src/moved.ts
commit "rename gone"
out=$("$LINKS" "$proj" 2>&1)
check "a cited file renamed after the stamp is a STALE line" \
  'printf "%s\n" "$out" | grep -qxF "STALE: docs/payments.md cites src/gone.ts, removed or renamed in 1 commit since checked at $gone_stamp"'
check "a cited path git never held is not reported" \
  '! printf "%s\n" "$out" | grep -qF "never-existed"'
g rm -q src/other.ts
printf '%s\n' 'Other is gone.' >>"$pay"
commit "remove other with its doc"
out=$("$LINKS" "$proj" 2>&1)
check "a removal committed with the doc is not counted against it" \
  '! printf "%s\n" "$out" | grep -qF "cites src/other.ts"'
"$DOCS" check --name payments "$proj" >/dev/null 2>&1
commit "restamp after rename"
head_now=$(g rev-parse --short HEAD)

leg="$proj/.agent/docs/legacy.md"
printf '%s\n%s' '<!-- Read when: legacy billing -->' '# Legacy without a final newline' >"$leg"
cp "$leg" "$before"
"$DOCS" check --name legacy "$proj" >/dev/null 2>&1
check "docs.sh check inserts a stamp after the hook and copies the rest byte for byte" \
  '[ "$(sed -n 2p "$leg")" = "<!-- Checked: $head_now -->" ] && { head -n 1 "$leg"; tail -n +3 "$leg"; } | cmp -s - "$before"'
check "docs.sh check refuses the routing table" \
  '! "$DOCS" check --name architecture "$proj" >/dev/null 2>&1'

printf '%s\n' '<!-- Read when: ghost -->' '<!-- Checked: deadbee -->' '# Ghost' 'See `src/client.ts`.' >"$proj/.agent/docs/ghost.md"
printf '%s\n' '<!-- Read when: junk -->' '<!-- Checked: not-a-sha -->' '# Junk' >"$proj/.agent/docs/junk.md"
out=$("$LINKS" "$proj" 2>&1)
rc=$?
check "a stamp that is not a commit is a one-line note, not a failure" \
  '[ "$rc" -eq 0 ] && [ "$(printf "%s\n" "$out" | grep -c "docs/ghost.md is stamped at deadbee, which is not a commit")" -eq 1 ] && printf "%s\n" "$out" | grep -qF "docs/junk.md is stamped at not-a-sha, which is not a commit" && ! printf "%s\n" "$out" | grep -qF "STALE: docs/ghost.md"'

plain="$tmp/plain"
cp -R "$proj" "$plain"
rm -rf "$plain/.git"
plain_doc="$plain/.agent/docs/payments.md"
cp "$plain_doc" "$before"
out=$("$plain/.agent/scripts/links.sh" "$plain" 2>&1)
rc=$?
check "outside a git repository the drift pass says so in one line and exits 0" \
  '[ "$rc" -eq 0 ] && [ "$(printf "%s\n" "$out" | grep -c "not a git repository with commits — drift check skipped")" -eq 1 ] && ! printf "%s\n" "$out" | grep -q "^STALE:"'
check "docs.sh check outside a git repository fails and writes nothing" \
  '! "$plain/.agent/scripts/docs.sh" check --name payments "$plain" >/dev/null 2>&1 && cmp -s "$plain_doc" "$before"'
"$plain/.agent/scripts/docs.sh" new --name fresh --read-when "fresh area" "$plain" >/dev/null 2>&1
check "docs.sh new outside a git repository writes an unstamped doc" \
  '[ "$(wc -l <"$plain/.agent/docs/fresh.md")" -eq 2 ] && ! grep -qF "Checked:" "$plain/.agent/docs/fresh.md"'

bare="$tmp/bare"
mkdir -p "$bare/.agent/docs"
printf '%s\n' '<!-- Read when: x -->' '# X' >"$bare/.agent/docs/x.md"
out=$(bash "$repo_root/scripts/links.sh" "$bare" 2>&1)
check "a node with no stamp prints nothing from the drift pass" \
  '! printf "%s\n" "$out" | grep -qE "drift|Checked|STALE"'

# A squash merge leaves the stamped commit behind. Only a clone shows it: the
# repository that made the branch still holds the commit.
hist="$tmp/hist"
h() { git -C "$hist" -c user.email=test@example.invalid -c user.name=test "$@"; }
mkdir -p "$hist/pkg/.agent/docs" "$hist/pkg/src"
h init -q
h symbolic-ref HEAD refs/heads/trunk
printf 'one\n' | tee "$hist/pkg/src/a.ts" "$hist/pkg/src/b.ts" >"$hist/pkg/src/c.ts"
h add -A && h commit -qm base
h checkout -qb feature
printf 'two\n' >"$hist/pkg/src/a.ts"
h commit -qam 'feature code'
squashed=$(h rev-parse --short HEAD)
printf '%s\n' '<!-- Read when: x -->' "<!-- Checked: $squashed -->" '# X' 'See `src/a.ts`, `src/b.ts` and `src/c.ts`.' >"$hist/pkg/.agent/docs/x.md"
h add -A && h commit -qm 'feature doc'
h checkout -q trunk
h merge -q --squash feature >/dev/null && h commit -qm 'squash the feature'
h branch -qD feature
printf 'three\n' >"$hist/pkg/src/a.ts"
h commit -qam 'later change'
h mv pkg/src/b.ts pkg/src/moved.ts && h commit -qm 'later rename'
git clone -q "file://$hist" "$tmp/hist-clone"
out=$(bash "$repo_root/scripts/links.sh" "$tmp/hist-clone/pkg" 2>&1)
check "a stamp lost in a squash merge still finds what changed after the merge, in a node below the repository root" \
  '! git -C "$tmp/hist-clone" cat-file -e "$squashed" 2>/dev/null && [ "$(grep "^STALE:" <<<"$out")" = "STALE: docs/x.md cites src/a.ts, changed in 1 commit since checked at $squashed
STALE: docs/x.md cites src/b.ts, removed or renamed in 1 commit since checked at $squashed" ]'

# Merging a commit older than the stamp into a branch that lacked it changes
# nothing the doc describes, though the merge differs from that branch.
stamped_at=$(h rev-parse HEAD)
h checkout -qb old "$(h rev-list --max-parents=0 HEAD)"
printf 'old\n' >"$hist/pkg/src/c.ts"
h commit -qam 'old line'
h merge -q -m 'bring trunk in' trunk~1
printf '%s\n' '<!-- Read when: x -->' "<!-- Checked: $stamped_at -->" '# X' 'See `src/a.ts` and `src/c.ts`.' >"$hist/pkg/.agent/docs/y.md"
rm "$hist/pkg/.agent/docs/x.md"
out=$(bash "$repo_root/scripts/links.sh" "$hist/pkg" 2>&1)
check "a merge that only brings in the stamped content is not a change, and a commit on the merged side is" \
  '[ "$(grep -c "^STALE:" <<<"$out")" = 1 ] && grep -q "^STALE: docs/y.md cites src/c.ts, changed in 1 commit since" <<<"$out"'

# A linked worktree under the root is another checkout of the project: the
# walk for project files leaves it out, so a file that exists only there does
# not resolve a citation.
wtp="$tmp/wtp"
mkdir -p "$wtp/.agent/docs" "$wtp/notes"
printf '%s\n' '<!-- Read when: x -->' '# X' 'See [main](present-in-main.md) and [worktree](only-in-worktree.md).' >"$wtp/.agent/docs/x.md"
printf '# Main\n' >"$wtp/notes/present-in-main.md"
git -C "$wtp" init -q
git -C "$wtp" -c user.email=test@example.invalid -c user.name=test add -A
git -C "$wtp" -c user.email=test@example.invalid -c user.name=test commit -qm base
git -C "$wtp" worktree add -q "$wtp/.wt/w1" -b w1
printf '# Worktree\n' >"$wtp/.wt/w1/only-in-worktree.md"
out=$(bash "$repo_root/scripts/links.sh" "$wtp" 2>&1)
check "a file that exists only in a linked worktree does not resolve a citation" \
  'printf "%s\n" "$out" | grep -qF "cites only-in-worktree.md"'
check "a project file outside the node still resolves a bare citation" \
  '! printf "%s\n" "$out" | grep -qF "cites present-in-main.md"'
out=$(cd "$wtp" && bash "$repo_root/scripts/links.sh" 2>&1)
check "the worktree is left out when the root is given as ." \
  'printf "%s\n" "$out" | grep -qF "cites only-in-worktree.md"'

printf '1..%d\n' "$((passes + failures))"
[ "$failures" -eq 0 ]
