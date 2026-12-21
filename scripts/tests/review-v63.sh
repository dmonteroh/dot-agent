#!/usr/bin/env bash
# shellcheck disable=SC2034

set -uo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/../.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/review-v63-test.XXXXXX") || exit 1
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT HUP INT TERM

passes=0
failures=0
pass() { printf 'ok - %s\n' "$1"; passes=$((passes + 1)); }
fail() { printf 'not ok - %s\n' "$1"; failures=$((failures + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

bin="$tmp/bin"
mkdir -p "$bin"
cp "$repo_root/scripts/review.sh" "$repo_root/scripts/review.conf" \
  "$repo_root/scripts/comments.sh" "$repo_root/scripts/comments.conf" "$bin/"
chmod +x "$bin/review.sh" "$bin/comments.sh"

work="$tmp/work"
mkdir -p "$work/src" "$work/tests" "$work/.agent/docs"
git -C "$work" init -q
git -C "$work" config user.email test@example.invalid
git -C "$work" config user.name test
printf 'export const existing = 1;\n' >"$work/src/base.ts"
git -C "$work" add src/base.ts
git -C "$work" commit -qm base
base=$(git -C "$work" rev-parse HEAD)

set +e
noop_out=$("$bin/review.sh" --base HEAD --root "$work" 2>&1)
noop_rc=$?
set -e
check "zero-diff review fails closed" '[ "$noop_rc" -eq 2 ] && grep -q "diff is empty" <<<"$noop_out"'

printf 'export function committedHelper() { return 1; }\n' >"$work/src/committed.ts"
git -C "$work" add src/committed.ts
git -C "$work" commit -qm committed
printf 'export function stagedHelper() { return 2; }\n' >"$work/src/staged.ts"
printf 'stagedHelper();\n' >"$work/tests/staged.test.ts"
git -C "$work" add src/staged.ts tests/staged.test.ts
printf 'export function helperAdded() { return existing; }\n' >>"$work/src/base.ts"
printf 'helperAdded();\n' >"$work/tests/base.test.ts"
printf 'export function spacedHelper() { return 3; }\n' >"$work/src/path with space.ts"
printf '| helper | path |\n|---|---|\n| committedHelper | src/committed.ts |\n' >"$work/.agent/docs/api-catalog.md"

before_index=$(git -C "$work" write-tree)
before_status=$(git -C "$work" status --porcelain=v1)
set +e
review_out=$("$bin/review.sh" --base "$base" --root "$work" 2>&1)
review_rc=$?
set -e
after_index=$(git -C "$work" write-tree)
after_status=$(git -C "$work" status --porcelain=v1)
check "committed staged unstaged and untracked changes are inspected without staging" \
  '[ "$review_rc" -eq 0 ] && [ "$before_index" = "$after_index" ] && [ "$before_status" = "$after_status" ] && grep -q "src/path with space.ts" <<<"$review_out"'
check "new export in an existing file is a catalog candidate" \
  'grep -q "REVIEW: CATALOG_CANDIDATE src/base.ts new helper .helperAdded." <<<"$review_out"'
check "catalog text suppresses only the catalog candidate" \
  '! printf "%s" "$review_out" | grep "CATALOG_CANDIDATE src/committed.ts" >/dev/null && grep -q "TEST_COVERAGE src/committed.ts" <<<"$review_out"'
check "related changed test filename suppresses coverage candidate" \
  '! printf "%s" "$review_out" | grep "TEST_COVERAGE src/base.ts" >/dev/null && ! printf "%s" "$review_out" | grep "TEST_COVERAGE src/staged.ts" >/dev/null'
check "source without a related changed test gets an advisory" \
  'grep -q "TEST_COVERAGE src/path with space.ts" <<<"$review_out"'

printf 'export function bracketed() {}\n' >"$work/src/[ab].ts"
printf 'export function plainA() {}\n' >"$work/src/a.ts"
printf 'export function spacedTracked() {}\n' >"$work/src/tracked path.ts"
printf 'export function quotedTracked() {}\n' >"$work/src/a\"quote.ts"
git -C "$work" add src
printf 'export function untrackedAgain() {}\n' >"$work/src/committed.ts"
git -C "$work" rm --cached -q src/committed.ts
batch=$("$bin/review.sh" --base HEAD --root "$work" 2>&1)
check "batched diffs keep pathspec characters, spaces and quoted paths literal" \
  'grep -F "src/[ab].ts new helper " <<<"$batch" | grep "bracketed" >/dev/null && ! grep -F "src/[ab].ts new helper " <<<"$batch" | grep "plainA" >/dev/null && grep -q "src/tracked path.ts new helper .spacedTracked." <<<"$batch" && grep -q "quote.ts new helper .quotedTracked." <<<"$batch"'
check "a staged deletion with an untracked replacement is reviewed once" \
  '[ "$(grep -c "committed.ts new helper .untrackedAgain." <<<"$batch")" = 1 ]'

{ printf '%s\n' 'TEST_PATH_RE=\bbase\b'; cat "$repo_root/scripts/review.conf"; } >"$bin/review.conf"
custom=$("$bin/review.sh" --base HEAD --root "$work" 2>&1)
check "custom test paths retain grep word boundaries" \
  'grep -qF "REVIEW: TEST_KEPT src/base.ts " <<<"$custom"'
cp "$repo_root/scripts/review.conf" "$bin/review.conf"

helpers="$tmp/helpers"
mkdir -p "$helpers/src" "$helpers/test" "$helpers/tests/checkout" "$helpers/.agent/docs"
git -C "$helpers" init -q
git -C "$helpers" config user.email test@example.invalid
git -C "$helpers" config user.name test
printf 'export const one = 1;\n' >"$helpers/src/one.ts"
git -C "$helpers" add . && git -C "$helpers" commit -qm base
helpers_base=$(git -C "$helpers" rev-parse HEAD)
printf 'export function buildOrderFixture() { return {}; }\nexport function sharedListed() { return 1; }\ntest("one", () => {});\n' >"$helpers/tests/order.test.ts"
printf 'def make_user():\n    return {}\n\ndef test_user():\n    assert make_user() == {}\n' >"$helpers/tests/test_users.py"
printf 'package x\n\nfunc NewServer() {}\n\nfunc TestServer(t *testing.T) {}\n' >"$helpers/tests/server_test.go"
printf 'fail() { echo no; }\n' >"$helpers/tests/run-test.sh"
printf 'const test = require("node:test");\ntest("users", () => {});\n' >"$helpers/test/users.js"
printf '#[test]\nfn users() {}\n' >"$helpers/tests/users.rs"
printf '#[test]\nfn checkout() {}\n' >"$helpers/tests/checkout/main.rs"
printf '| helper | path |\n|---|---|\n| sharedListed | tests/order.test.ts |\n' >"$helpers/.agent/docs/test-catalog.md"
set +e
helpers_out=$("$bin/review.sh" --base "$helpers_base" --root "$helpers" 2>&1)
helpers_rc=$?
set -e
check "an exported test helper outside the source roots is a catalog candidate" \
  '[ "$helpers_rc" -eq 0 ] && grep -q "^REVIEW: CATALOG_CANDIDATE tests/order.test.ts new test helper .buildOrderFixture." <<<"$helpers_out"'
check "a cataloged test helper draws no candidate" \
  '! grep -q "sharedListed" <<<"$helpers_out"'
check "Python and Go test helpers are candidates and their test cases are not" \
  'grep -q "CATALOG_CANDIDATE tests/test_users.py new test helper .make_user." <<<"$helpers_out" && grep -q "CATALOG_CANDIDATE tests/server_test.go new test helper .NewServer." <<<"$helpers_out" && ! grep -q "helper .test_user.\|helper .TestServer." <<<"$helpers_out"'
check "shell test files and test files draw no TEST_COVERAGE" \
  '! printf "%s\n" "$helpers_out" | grep "run-test.sh" | grep -v "^REVIEW: TEST_KEPT " >/dev/null && ! grep -q "TEST_COVERAGE tests/" <<<"$helpers_out"'
check "Node and Cargo test targets retain their directory conventions" \
  'grep -qF "REVIEW: TEST_KEPT test/users.js " <<<"$helpers_out" && grep -qF "REVIEW: TEST_KEPT tests/users.rs " <<<"$helpers_out" && grep -qF "REVIEW: TEST_KEPT tests/checkout/main.rs " <<<"$helpers_out"'

sed 's/^MAX_FINDINGS=.*/MAX_FINDINGS=1/' "$bin/review.conf" >"$bin/review.conf.tmp"
mv "$bin/review.conf.tmp" "$bin/review.conf"
set +e
bounded_out=$("$bin/review.sh" --base "$base" --root "$work" 2>&1)
bounded_rc=$?
set -e
check "bounded review makes omitted findings visible" \
  '[ "$bounded_rc" -eq 0 ] && [ "$(printf "%s\n" "$bounded_out" | grep -c "^REVIEW: \(CATALOG_CANDIDATE\|TEST_COVERAGE\) ")" -eq 1 ] && grep -q "^REVIEW: FINDINGS_TRUNCATED review.conf [1-9][0-9]* additional candidate(s) omitted by MAX_FINDINGS=1$" <<<"$bounded_out"'

sed 's/^MAX_FINDINGS=.*/MAX_FINDINGS=0/' "$bin/review.conf" >"$bin/review.conf.tmp"
mv "$bin/review.conf.tmp" "$bin/review.conf"
set +e
zero_max_out=$("$bin/review.sh" --base "$base" --root "$work" 2>&1)
zero_max_rc=$?
set -e
check "MAX_FINDINGS zero is rejected instead of certifying clean" \
  '[ "$zero_max_rc" -eq 2 ] && grep -q "must be greater than zero" <<<"$zero_max_out"'
sed 's/^MAX_FINDINGS=.*/MAX_FINDINGS=20/' "$bin/review.conf" >"$bin/review.conf.tmp"
mv "$bin/review.conf.tmp" "$bin/review.conf"

set +e
bad_base_out=$("$bin/review.sh" --base refs/heads/does-not-exist --root "$work" 2>&1)
bad_base_rc=$?
set -e
check "missing base is a clear inspection failure" \
  '[ "$bad_base_rc" -eq 2 ] && grep -q "base ref.*not found" <<<"$bad_base_out"'

printf '// Build the rows\n' >>"$work/src/path with space.ts"
set +e
blocked_out=$("$bin/review.sh" --base "$base" --root "$work" 2>&1)
blocked_rc=$?
set -e
check "comment gate retains ownership of blocking status" \
  '[ "$blocked_rc" -eq 1 ] && grep -q "^BLOCK:" <<<"$blocked_out" && grep -q "REVIEW: TEST_COVERAGE" <<<"$blocked_out"'

review_conf_set() { sed "s|^$1=.*|$1=$2|" "$repo_root/scripts/review.conf" >"$bin/review.conf"; }

scratch="$tmp/scratch"
mkdir -p "$scratch/src" "$scratch/tests" "$scratch/docs/design/empty-state"
git -C "$scratch" init -q
git -C "$scratch" config user.email test@example.invalid
git -C "$scratch" config user.name test
printf 'export const pay = 1;\n' >"$scratch/src/pay.ts"
printf 'pay;\n' >"$scratch/tests/kept.test.ts"
printf 'pay;\n' >"$scratch/tests/gone.test.ts"
printf '# Empty state\n' >"$scratch/docs/design/empty-state/spec.md"
printf 'tmp/scratch/ignored/\n' >"$scratch/.gitignore"
git -C "$scratch" add . && git -C "$scratch" commit -qm base
scratch_base=$(git -C "$scratch" rev-parse HEAD)
printf 'pay + 1;\n' >>"$scratch/src/pay.ts"
mkdir -p "$scratch/tmp/scratch/ignored" "$scratch/tmp/scratch/deep dir"
printf 'export function scratchHelper() { return 1; }\n' >"$scratch/tmp/scratch/pay.test.ts"
printf 'pay;\n' >"$scratch/tmp/scratch/ignored/a.test.ts"
printf 'notes\n' >"$scratch/tmp/scratch/deep dir/notes.txt"

set +e
scratch_out=$("$bin/review.sh" --base "$scratch_base" --root "$scratch" 2>&1)
scratch_rc=$?
set -e
check "leftover scratch files draw one advisory line, ignored by Git or not" \
  '[ "$scratch_rc" -eq 0 ] && [ "$(printf "%s\n" "$scratch_out" | grep -c "^REVIEW: SCRATCH_LEFT ")" -eq 1 ] && grep -qx "REVIEW: SCRATCH_LEFT tmp/scratch 3 scratch file(s) remain; delete yours when the task ends" <<<"$scratch_out"'
check "an unignored scratch file is no candidate of its own" \
  '! grep -q "tmp/scratch/pay.test.ts" <<<"$scratch_out"'
check "a scratch test is not a changed kept test, and the source is told how to prove the change" \
  'grep -qx "REVIEW: TEST_COVERAGE src/pay.ts no changed test file was detected; prove the change with a scratch test, or name the kept test that covers it" <<<"$scratch_out"'

printf '\nEmpty state design.\n' >>"$scratch/docs/design/empty-state/spec.md"
printf '# Pay design\n' >"$scratch/docs/design/pay.spec.markdown"
printf '# Test notes\n' >"$scratch/tests/notes.MD"
printf '# Test examples\n' >"$scratch/tests/examples.mdx"
for test_pattern in default '[.][mM]'; do
  if [ "$test_pattern" != default ]; then
    review_conf_set TEST_PATH_RE "$test_pattern"
  fi
  markdown_out=$("$bin/review.sh" --base "$scratch_base" --root "$scratch" 2>&1)
  check "Markdown changes cannot count as tests with the $test_pattern test pattern" \
    '! grep -q "^REVIEW: TEST_KEPT " <<<"$markdown_out" && grep -q "^REVIEW: TEST_COVERAGE src/pay.ts no changed test file was detected;" <<<"$markdown_out"'
done
cp "$repo_root/scripts/review.conf" "$bin/review.conf"

printf '{"pay": 1}\n' >"$scratch/tests/pay.test.json"
mkdir -p "$scratch/tests/common"
printf 'export const fixture = 1;\n' >"$scratch/tests/pay-fixture.ts"
printf 'pub fn fixture() {}\n' >"$scratch/tests/common/mod.rs"
mkdir -p "$scratch/lib"
printf 'export const count = 1;\n' >"$scratch/lib/contest.ts"
for test_pattern in default legacy; do
  if [ "$test_pattern" = legacy ]; then
    {
      printf '%s\n' 'TEST_PATH_RE=(^|/)(test|tests|spec|specs)/|(^|/)[^/]*(test|spec)\.[^/]+$'
      cat "$repo_root/scripts/review.conf"
    } >"$bin/review.conf"
  fi
  fixture_out=$("$bin/review.sh" --base "$scratch_base" --root "$scratch" 2>&1)
  check "test directories and partial names do not make fixtures, data, or source files tests with the $test_pattern test pattern" \
    '! grep -q "^REVIEW: TEST_KEPT " <<<"$fixture_out" && grep -q "^REVIEW: TEST_COVERAGE src/pay.ts no changed test file was detected;" <<<"$fixture_out"'
done
cp "$repo_root/scripts/review.conf" "$bin/review.conf"

mkdir -p "$scratch/custom"
printf 'check_panel\n' >"$scratch/custom/entry.rb"
{
  printf '%s\n' 'TEST_PATH_RE=(^|/)(test|tests|spec|specs)/|(^|/)[^/]*(test|spec)\.[^/]+$|^custom/entry\.rb$'
  cat "$repo_root/scripts/review.conf"
} >"$bin/review.conf"
extended_out=$("$bin/review.sh" --base "$scratch_base" --root "$scratch" 2>&1)
check "an extension of the legacy pattern preserves the custom test and rejects non-tests" \
  '[ "$(grep -c "^REVIEW: TEST_KEPT " <<<"$extended_out")" -eq 1 ] && grep -qF "REVIEW: TEST_KEPT custom/entry.rb " <<<"$extended_out"'
cp "$repo_root/scripts/review.conf" "$bin/review.conf"

printf 'pay + 1;\n' >>"$scratch/tests/kept.test.ts"
printf 'pay;\n' >"$scratch/tests/new one.test.ts"
git -C "$scratch" rm -q tests/gone.test.ts
set +e
kept_out=$("$bin/review.sh" --base "$scratch_base" --root "$scratch" 2>&1)
kept_rc=$?
set -e
check "a modified and an added kept test each draw TEST_KEPT, a deleted one and a scratch one do not" \
  '[ "$kept_rc" -eq 0 ] && [ "$(printf "%s\n" "$kept_out" | grep -c "^REVIEW: TEST_KEPT ")" -eq 2 ] && grep -qx "REVIEW: TEST_KEPT tests/kept.test.ts a kept test changed; name the rule it protects that no kept test protects, or prove the change with a scratch test instead" <<<"$kept_out" && grep -qx "REVIEW: TEST_KEPT tests/new one.test.ts a kept test changed; name the rule it protects that no kept test protects, or prove the change with a scratch test instead" <<<"$kept_out"'

review_conf_set MAX_FINDINGS 1
set +e
kept_bounded_out=$("$bin/review.sh" --base "$scratch_base" --root "$scratch" 2>&1)
set -e
check "TEST_KEPT counts toward MAX_FINDINGS and SCRATCH_LEFT does not" \
  'grep -qx "REVIEW: FINDINGS_TRUNCATED review.conf 2 additional candidate(s) omitted by MAX_FINDINGS=1" <<<"$kept_bounded_out" && grep -q "^REVIEW: SCRATCH_LEFT tmp/scratch 3 " <<<"$kept_bounded_out"'

review_conf_set SCRATCH_DIR ''
set +e
scratch_off_out=$("$bin/review.sh" --base "$scratch_base" --root "$scratch" 2>&1)
scratch_off_rc=$?
set -e
check "an empty SCRATCH_DIR names no scratch folder, so its files read as kept tests" \
  '[ "$scratch_off_rc" -eq 0 ] && ! grep -q "SCRATCH_LEFT" <<<"$scratch_off_out" && grep -q "^REVIEW: TEST_KEPT tmp/scratch/pay.test.ts " <<<"$scratch_off_out"'

review_conf_set SCRATCH_DIR tmp/scratch/
set +e
scratch_slash_out=$("$bin/review.sh" --base "$scratch_base" --root "$scratch" 2>&1)
set -e
check "a trailing slash on SCRATCH_DIR names the same folder" \
  'grep -qx "REVIEW: SCRATCH_LEFT tmp/scratch 3 scratch file(s) remain; delete yours when the task ends" <<<"$scratch_slash_out" && ! grep -q "tmp/scratch/pay.test.ts" <<<"$scratch_slash_out"'

for bad_scratch in /abs/scratch tmp/../scratch; do
  review_conf_set SCRATCH_DIR "$bad_scratch"
  set +e
  bad_scratch_out=$("$bin/review.sh" --base "$scratch_base" --root "$scratch" 2>&1)
  bad_scratch_rc=$?
  set -e
  check "SCRATCH_DIR=$bad_scratch is refused in one line that says what to fix" \
    '[ "$bad_scratch_rc" -eq 2 ] && [ "$bad_scratch_out" = "review.sh: SCRATCH_DIR must be a folder inside the project, not an absolute path or one with a .. part: $bad_scratch. Set a project-relative folder in review.conf, or leave the value empty to turn scratch prompts off" ]'
done

node="$tmp/node"
mkdir -p "$node/.agent/scripts" "$node/.agent/rules" "$node/.agent/docs" "$node/.agent/memory"
cp "$repo_root/scripts/status.sh" "$node/.agent/scripts/status.sh"
cat >"$node/.agent/scripts/status.conf" <<'EOF'
PROBE_TOOLS=dot-agent-v63-missing-tool
MEMORY_MAX_WORDS=1
EOF
cat >"$node/.agent/session-log.md" <<'EOF'
- [2026-09-27] (test) fixture. verify: pass
EOF
cat >"$node/.agent/memory.md" <<'EOF'
- [fact](memory/fact.md) — fixture
EOF
printf 'several words in fact\n' >"$node/.agent/memory/fact.md"
cat >"$node/.agent/rules/contract.md" <<'EOF'
# Contract
## Project guardrails
- Test: true
EOF
printf '# Quality bar\n' >"$node/.agent/rules/quality-bar.md"
printf -- '- Keep the fixture deterministic.\n' >"$node/.agent/rules/learned.md"
cat >"$node/.agent/purpose.md" <<'EOF'
---
dot-agent:
  version: 6.3
  indexes: manual
---
# Purpose
EOF
cat >"$node/.agent/docs/fenced.md" <<'EOF'
<!-- Read when: testing fenced headings -->
# Fenced
## Real section

```markdown
## Example heading
```

~~~text
## Another example heading
~~~
EOF
cat >"$node/.agent/docs/architecture.md" <<'EOF'
# Architecture

### `fenced.md`
- **Read when:** testing fenced headings
- **Sections:** Real section
EOF

set +e
status_tsv=$(HOME="$tmp/home" bash "$repo_root/scripts/status.sh" --format tsv "$node" 2>&1)
status_rc=$?
set -e
check "size-only status finding is advisory with a stable code" \
  '[ "$status_rc" -eq 0 ] && grep -q $'"'"'^advisory\tMEMORY_RECORD_OVERSIZE\tmemory/fact.md\t'"'"' <<<"$status_tsv"'
check "fenced example headings are not treated as routed sections" \
  '! grep -q $'"'"'\tDOC_SECTIONS_MISSING\tdocs/fenced.md\t'"'"' <<<"$status_tsv"'
check "tool availability is omitted from findings-only TSV" \
  '! grep -Eq $'"'"'\tTOOLS_(MISSING|BSD_SED)\t'"'"' <<<"$status_tsv"'
status_tools_text=$(HOME="$tmp/home" bash "$repo_root/scripts/status.sh" "$node")
check "tool availability remains in default status text" \
  'grep -q "^TOOLS: not installed: dot-agent-v63-missing-tool$" <<<"$status_tools_text"'

printf 'legacy migration payload\n' >"$node/.agent/memory/legacy.md"
legacy_tsv=$(HOME="$tmp/home" bash "$repo_root/scripts/status.sh" --format tsv "$node")
check "legacy unsplit memory is blocking migration state" \
  'grep -q $'"'"'^block\tMEMORY_LEGACY_UNSPLIT\tmemory/legacy.md\t'"'"' <<<"$legacy_tsv"'
rm "$node/.agent/memory/legacy.md"

rm "$node/.agent/memory.md"
set +e
status_text=$(HOME="$tmp/home" bash "$repo_root/scripts/status.sh" "$node" 2>&1)
text_rc=$?
status_tsv=$(HOME="$tmp/home" bash "$repo_root/scripts/status.sh" --format tsv "$node" 2>&1)
tsv_rc=$?
set -e
check "default status text remains byte-compatible for canonical finding" \
  '[ "$text_rc" -eq 0 ] && grep -qx "REPAIR: memory.md missing/empty" <<<"$status_text"'
check "canonical status finding is blocking and coded" \
  '[ "$tsv_rc" -eq 0 ] && grep -q $'"'"'^block\tCANONICAL_MEMORY_MISSING\tmemory.md\tmissing/empty$'"'"' <<<"$status_tsv"'
check "TSV contains findings only" \
  '! grep -Eq "^(LOAD:|PAYLOAD:|- \[)" <<<"$status_tsv"'

tab_doc=$'tab\tname.md'
printf '# Tab doc\n' >"$node/.agent/docs/$tab_doc"
escaped=$(HOME="$tmp/home" bash "$repo_root/scripts/status.sh" --format tsv "$node")
check "TSV escapes control characters in paths" \
  'grep -Fq $'"'"'block\tDOC_HOOK_MISSING\tdocs/tab\\tname.md\t'"'"' <<<"$escaped"'

set +e
missing_root_out=$(bash "$repo_root/scripts/status.sh" "$tmp/no-node" 2>&1)
missing_root_rc=$?
combo_out=$(bash "$repo_root/scripts/status.sh" --format tsv --load "$node" 2>&1)
combo_rc=$?
set -e
check "status preserves usage-error exit code" '[ "$missing_root_rc" -eq 1 ]'
check "structured load refusal is clear" \
  '[ "$combo_rc" -eq 1 ] && grep -q "cannot be combined" <<<"$combo_out"'

printf '1..%d\n' "$((passes + failures))"
[ "$failures" -eq 0 ]
