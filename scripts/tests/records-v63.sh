#!/usr/bin/env bash

set -u
export LC_ALL=C

here=$(CDPATH='' cd -- "$(dirname "$0")/../.." && pwd -P) || exit 1
tmp=$(mktemp -d "${TMPDIR:-/tmp}/records-v63.XXXXXX") || exit 1
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
n=0
failed=0

ok() { n=$((n + 1)); printf 'ok %d - %s\n' "$n" "$1"; }
bad() { n=$((n + 1)); failed=$((failed + 1)); printf 'not ok %d - %s\n' "$n" "$1"; }
assert_file_has() { grep -qF -- "$2" "$1" && ok "$3" || bad "$3"; }

node="$tmp/node"
mkdir -p "$node/.agent/rules/learned" "$node/.agent/memory" "$node/.agent/docs" "$node/src"
printf '%s\n' '# Purpose' 'refundPayment service' '  indexes: generated' >"$node/.agent/purpose.md"
printf '%s\n' '# Core rules' 'Never expose secret tokens.' >"$node/.agent/rules/core.md"
printf '%s\n' '# Memory' >"$node/.agent/memory.md"
printf '%s\n' '- [2026-01-01] Keep refund retry bounded. Trigger: refund work.' >"$node/.agent/rules/learned/aaaaaaaaaaaa.md"

generated=$(printf '%s\n' '- [2026-09-27] Keep refund retry bounded. Trigger: refund work.' | "$here/scripts/learn.sh" lookup --file - "$node")
printf '%s\n' "$generated" | grep -qF "duplicate	$node/.agent/rules/learned/aaaaaaaaaaaa.md" && ok 'generated lookup ignores leading dates for duplicate bodies' || bad 'generated lookup ignores leading dates for duplicate bodies'
one_term=$(printf '%s\n' '- [2026-09-27] Refund receipts expire nightly.' | "$here/scripts/learn.sh" lookup --file - "$node")
[ -z "$one_term" ] && ok 'generated lookup omits a record that shares one term' || bad "generated lookup omits a record that shares one term: $one_term"

printf '%s\n' '- [2026-01-01] Boundary text follows.' >"$node/.agent/rules/learned/bbbbbbbbbbbb.md"
printf '\034fabricated-record\n' >>"$node/.agent/rules/learned/bbbbbbbbbbbb.md"
printf '%s\n' 'separator proof' >>"$node/.agent/rules/learned/bbbbbbbbbbbb.md"
separator_candidate="$tmp/separator-candidate.md"
printf '%s\n' '- [2026-09-27] Boundary text follows.' >"$separator_candidate"
printf '\034fabricated-record\n' >>"$separator_candidate"
printf '%s\n' 'separator proof' >>"$separator_candidate"
separator_learn=$("$here/scripts/learn.sh" lookup --file "$separator_candidate" "$node")
if printf '%s\n' "$separator_learn" | grep -qF "duplicate	$node/.agent/rules/learned/bbbbbbbbbbbb.md" && ! printf '%s\n' "$separator_learn" | grep -q 'fabricated-record'; then
  ok 'learned scan treats the old separator as record body text'
else
  bad 'learned scan treats the old separator as record body text'
fi

if printf '%s\n' '- [2026-09-27] Keep refund retry bounded. Trigger: refund work.' | "$here/scripts/learn.sh" new --file - "$node" >/dev/null 2>&1; then status=0; else status=$?; fi
[ "$status" -eq 5 ] && ok 'new refuses a date-only duplicate with legacy exit 5' || bad 'new refuses a date-only duplicate with legacy exit 5'

written=$(printf '%s\n' '- [2026-09-27] Calibrate zircon widgets before launch.' | "$here/scripts/learn.sh" new --file - "$node" 2>/dev/null)
learn_id=$(printf '%s\n' "$written" | awk -F '\t' '$1=="written" {print $2}')
learn_version=$(printf '%s\n' "$written" | awk -F '\t' '$1=="written" {print $3}')
[ -n "$learn_id" ] && [ -n "$learn_version" ] && ok 'generated new still returns identity and version' || bad 'generated new still returns identity and version'
revised=$(printf '%s\n' '- [2026-09-27] Recalibrate zircon widgets before launch.' | "$here/scripts/learn.sh" revise "$learn_id" --file - --expected "$learn_version" "$node" 2>/dev/null)
revised_version=$(printf '%s\n' "$revised" | awk -F '\t' '$1=="revised" {print $3}')
[ -n "$revised_version" ] && [ "$revised_version" != "$learn_version" ] && ok 'generated revise preserves expected-version behavior' || bad 'generated revise preserves expected-version behavior'
if printf '%s\n' '- [2026-09-27] Retune zircon widgets before launch.' | "$here/scripts/learn.sh" revise "$learn_id" --file - --expected stale "$node" >/dev/null 2>&1; then status=0; else status=$?; fi
[ "$status" -eq 3 ] && ok 'generated revise retains stale exit 3' || bad 'generated revise retains stale exit 3'
# new makes the caller name the records and contract sections it resembles.
gate="$tmp/gate"
mkdir -p "$gate/.agent/rules/learned"
printf '%s\n' '# Purpose' '  indexes: generated' >"$gate/.agent/purpose.md"
printf '%s\n' '# Contract' '' '## Self-learning' '' '- A correction starts review and does not require a record.' '- Put area mechanics in the owning doc, never in learned rules.' '' '## Verification contract' '' '- Run the configured checks before reporting.' >"$gate/.agent/rules/contract.md"
printf '%s\n' '- [2026-01-01] Retry a failed refund call at most three times. Trigger: refund storm.' >"$gate/.agent/rules/learned/111111111111.md"
printf '%s\n' '- [2026-01-01] Never retry a refund that the gateway already settled. Trigger: double refund.' >"$gate/.agent/rules/learned/222222222222.md"
printf '%s\n' '- [2026-01-01] Name every fixture after the behavior it shows. Trigger: unclear tests.' >"$gate/.agent/rules/learned/333333333333.md"
near='- [2026-09-27] Retry a refund call only while the gateway has not settled. Trigger: refund work.'
learn_new() { printf '%s\n' "$near" | "$here/scripts/learn.sh" new --file - "$@" "$gate" >"$tmp/gate.out" 2>"$tmp/gate.err"; }
learn_new; status=$?
[ "$status" -eq 4 ] && grep -q '111111111111.md' "$tmp/gate.err" && grep -q '222222222222.md' "$tmp/gate.err" && ! grep -q '333333333333' "$tmp/gate.err" \
  && ok 'new refuses a near candidate at exit 4 and lists the near records only' || bad 'new refuses a near candidate at exit 4 and lists the near records only'
grep -q 'Never retry a refund that the gateway already settled' "$tmp/gate.err" && tail -1 "$tmp/gate.err" | grep -q 'learn.sh revise.*--distinct-from' \
  && ok 'the refusal prints each rule and offers revise before --distinct-from' || bad 'the refusal prints each rule and offers revise before --distinct-from'
learn_new --distinct-from 111111111111; status=$?
[ "$status" -eq 4 ] && grep -q '222222222222' "$tmp/gate.err" && ! grep -q '111111111111' "$tmp/gate.err" && ok 'new refuses a partial --distinct-from and lists what is unnamed' || bad 'new refuses a partial --distinct-from and lists what is unnamed'
learn_new --distinct; status=$?
[ "$status" -eq 2 ] && ok '--distinct alone is a usage error' || bad '--distinct alone is a usage error'
learn_new --distinct-from '111111111111 , 222222222222'; status=$?
[ "$status" -eq 0 ] && grep -q '^written	' "$tmp/gate.out" && ok 'naming every listed record writes the candidate' || bad 'naming every listed record writes the candidate'
near='- [2026-09-27] Keep area mechanics in the owning doc and out of learned rules. Trigger: a correction.'
learn_new; status=$?
[ "$status" -eq 4 ] && grep -q '^  contract:Self-learning ' "$tmp/gate.err" && ! grep -q 'contract:Verification' "$tmp/gate.err" && tail -1 "$tmp/gate.err" | grep -q 'A rule the contract already states is not a learned rule' \
  && ok 'new refuses a candidate that restates a contract section and names the heading' || bad 'new refuses a candidate that restates a contract section and names the heading'
learn_new --distinct-from contract:Self-learning; status=$?
[ "$status" -eq 0 ] && ok 'naming the section writes the candidate' || bad 'naming the section writes the candidate'

retire_refused() { # expects a refusal at exit 2 that leaves the record in place
  if "$here/scripts/learn.sh" retire "$learn_id" --expected "$revised_version" "$@" "$node" >/dev/null 2>&1; then status=0; else status=$?; fi
  [ "$status" -eq 2 ] && [ -e "$node/.agent/rules/learned/$learn_id.md" ]
}
retire_refused && ok 'retire without --enforced-by is refused' || bad 'retire without --enforced-by is refused'
retire_refused --enforced-by scripts/no-such-check.sh && ok 'retire naming a missing enforcer is refused' || bad 'retire naming a missing enforcer is refused'
retire_refused --enforced-by /etc/hosts && ok 'retire naming a path outside the root is refused' || bad 'retire naming a path outside the root is refused'
retire_refused --enforced-by ../outside && ok 'retire naming a parent path is refused' || bad 'retire naming a parent path is refused'
retire_refused --enforced-by ".agent/rules/learned/$learn_id.md" && ok 'retire naming the record itself is refused' || bad 'retire naming the record itself is refused'
"$here/scripts/learn.sh" retire "$learn_id" --expected "$revised_version" --enforced-by .agent/rules/core.md "$node" >/dev/null 2>&1
[ ! -e "$node/.agent/rules/learned/$learn_id.md" ] && ok 'generated retire retains versioned removal' || bad 'generated retire retains versioned removal'

learn_race_bin="$tmp/learn-race-bin"
learn_race_state="$tmp/learn-race-state"
learn_real_git=$(command -v git)
mkdir -p "$learn_race_bin"
cat >"$learn_race_bin/git" <<'EOF'
#!/bin/sh
race_output=$("$LEARN_REAL_GIT" "$@") || exit $?
if [ "$1" = hash-object ] && [ "${4-}" = "$LEARN_RACE_TARGET" ]; then
  race_count=$(cat "$LEARN_RACE_STATE" 2>/dev/null || printf '0')
  race_count=$((race_count + 1))
  printf '%s\n' "$race_count" >"$LEARN_RACE_STATE"
  if [ "$race_count" -eq 1 ]; then
    printf '%s\n' "$LEARN_RACE_NEWER" >"$LEARN_RACE_TARGET"
  fi
fi
printf '%s\n' "$race_output"
EOF
chmod +x "$learn_race_bin/git"

revise_race_target="$node/.agent/rules/learned/cccccccccccc.md"
revise_race_newer='- [2026-09-27] Preserve the newer revise race record.'
printf '%s\n' '- [2026-09-27] Original revise race record.' >"$revise_race_target"
revise_race_expected=$(git hash-object --no-filters -- "$revise_race_target")
rm -f "$learn_race_state"
if printf '%s\n' '- [2026-09-27] Candidate revise race record.' \
  | LEARN_REAL_GIT="$learn_real_git" LEARN_RACE_TARGET="$revise_race_target" \
    LEARN_RACE_STATE="$learn_race_state" LEARN_RACE_NEWER="$revise_race_newer" \
    PATH="$learn_race_bin:$PATH" "$here/scripts/learn.sh" revise cccccccccccc --file - \
      --expected "$revise_race_expected" "$node" >/dev/null 2>&1; then
  status=0
else
  status=$?
fi
[ "$status" -eq 3 ] && grep -qxF -- "$revise_race_newer" "$revise_race_target" \
  && ok 'learn revise rechecks expected immediately before publication' \
  || bad 'learn revise rechecks expected immediately before publication'

retire_race_target="$node/.agent/rules/learned/dddddddddddd.md"
retire_race_newer='- [2026-09-27] Preserve the newer retire race record.'
printf '%s\n' '- [2026-09-27] Original retire race record.' >"$retire_race_target"
retire_race_expected=$(git hash-object --no-filters -- "$retire_race_target")
rm -f "$learn_race_state"
if LEARN_REAL_GIT="$learn_real_git" LEARN_RACE_TARGET="$retire_race_target" \
  LEARN_RACE_STATE="$learn_race_state" LEARN_RACE_NEWER="$retire_race_newer" \
  PATH="$learn_race_bin:$PATH" "$here/scripts/learn.sh" retire dddddddddddd \
    --expected "$retire_race_expected" --enforced-by .agent/rules/core.md "$node" >/dev/null 2>&1; then
  status=0
else
  status=$?
fi
[ "$status" -eq 3 ] && grep -qxF -- "$retire_race_newer" "$retire_race_target" \
  && ok 'learn retire rechecks expected immediately before removal' \
  || bad 'learn retire rechecks expected immediately before removal'

manual="$tmp/manual"
mkdir -p "$manual/.agent/rules" "$manual/.agent/docs"
printf '%s\n' '# Purpose' '  indexes: manual' >"$manual/.agent/purpose.md"
printf '%s\n' '# Learned' '- [2026-02-02] Keep refund retry bounded. Trigger: refund work.' >"$manual/.agent/rules/learned.md"
manual_result=$(printf '%s\n' '- [2026-09-27] Keep refund retry bounded. Trigger: refund work.' | "$here/scripts/learn.sh" lookup --file - "$manual")
printf '%s\n' "$manual_result" | grep -qF "duplicate	$manual/.agent/rules/learned.md" && ok 'manual learned lookup reads without migrating storage' || bad 'manual learned lookup reads without migrating storage'
[ ! -d "$manual/.agent/rules/learned" ] && ok 'manual lookup creates no generated record directory' || bad 'manual lookup creates no generated record directory'
printf '%s\n' '- [2026-02-03] Keep refund retry bounded per provider.' >>"$manual/.agent/rules/learned.md"
manual_near=$(printf '%s\n' '- [2026-09-27] Keep refund retry bounded for card payments.' | "$here/scripts/learn.sh" lookup --file - "$manual")
[ "$(printf '%s\n' "$manual_near" | cut -f1,2)" = "overlap	$manual/.agent/rules/learned.md" ] && ok 'manual lookup prints one line for several near rules' || bad "manual lookup prints one line for several near rules: $manual_near"

"$here/scripts/docs.sh" new --name service-catalog --read-when 'ANY service work' "$node" >/dev/null
printf '%s\n' '' '## Building blocks' 'refundPayment lives here.' >>"$node/.agent/docs/service-catalog.md"
for x in 1 2 3 4 5; do
  printf '%s\n' "refund item $x" >"$node/.agent/memory/item-$x.md"
  printf -- '- [Item %s](memory/item-%s.md) — refund item\n' "$x" "$x" >>"$node/.agent/memory.md"
done
bounded_err="$tmp/bounded.err"
bounded=$("$here/scripts/memory.sh" lookup --query refund --limit 3 "$node" 2>"$bounded_err")
[ "$(printf '%s\n' "$bounded" | awk 'NF{n++} END{print n+0}')" -eq 3 ] && ok 'canonical lookup enforces its result bound' || bad 'canonical lookup enforces its result bound'
printf '%s\n' "$bounded" | awk -F '\t' 'NF!=4 || $2 !~ /^\.agent\// || length($4)>240 {bad=1} END{exit bad}' && ok 'lookup returns bounded paths, versions, and excerpts' || bad 'lookup returns bounded paths, versions, and excerpts'
grep -Eq 'lookup showed 3 of [4-9][0-9]* matches; rerun with --limit [4-9][0-9]*' "$bounded_err" && ok 'bounded lookup reports shown and total counts with a follow-up limit' || bad 'bounded lookup reports shown and total counts with a follow-up limit'

printf 'mercury planet\n' >"$node/.agent/memory/aaa.md"
printf 'mercury orbit\n' >"$node/.agent/memory/zzz.md"
pair=$("$here/scripts/memory.sh" lookup --query 'mercury orbit' --limit 2 "$node")
expected=$(printf 'exact\t.agent/memory/zzz.md\t%s\tmercury orbit\noverlap\t.agent/memory/aaa.md\t%s\tmercury planet' \
  "$(printf 'mercury orbit\n' | git hash-object --stdin)" "$(printf 'mercury planet\n' | git hash-object --stdin)")
[ "$pair" = "$expected" ] && ok 'lookup keeps versions aligned when an exact hit outranks earlier overlaps' || bad 'lookup reordered versions or lost the exact hit'

ranked="$tmp/ranked"
mkdir -p "$ranked/.agent/memory" "$ranked/.agent/rules"
printf '# Purpose\n' >"$ranked/.agent/purpose.md"
printf '# Memory\n' >"$ranked/.agent/memory.md"
for x in {10..40}; do
  printf -- '---\ndate: 2026-01-01\nscope: project\ntype: fact\n---\n\nThe audit of vendor %s closed.\n' "$x" >"$ranked/.agent/memory/a-$x.md"
done
printf -- '---\ndate: 2026-01-01\nscope: project\ntype: fact\n---\n\nBackup retention is 30 days.\nIncident reports use Finnish language for the audit trail.\n' >"$ranked/.agent/memory/z-wording.md"
best=$("$here/scripts/memory.sh" lookup --query 'incident language audits' "$ranked" 2>/dev/null | head -n 1 | cut -f2,4)
[ "$best" = ".agent/memory/z-wording.md	Incident reports use Finnish language for the audit trail." ] \
  && ok 'lookup puts the fact matching the most words first and quotes its matching line' || bad "lookup puts the fact matching the most words first and quotes its matching line: $best"
best=$("$here/scripts/memory.sh" lookup --query 'how long do we keep backups' "$ranked" 2>/dev/null | cut -f2,4)
[ "$best" = ".agent/memory/z-wording.md	Backup retention is 30 days." ] \
  && ok 'lookup matches a word through its ending' || bad "lookup matches a word through its ending: $best"
[ -z "$("$here/scripts/memory.sh" lookup --query 'project scope' "$ranked" 2>/dev/null)" ] \
  && ok 'lookup does not match a fact on its frontmatter' || bad 'lookup does not match a fact on its frontmatter'
printf -- '---\ndate: 2026-01-01\n---\n\nDo not release on Friday, it is not supported.\n' >"$ranked/.agent/memory/b-friday.md"
printf 'CHANGELOG.md holds the notes for customers.\n' >"$ranked/.agent/memory/c-changelog.md"
best=$("$here/scripts/memory.sh" lookup --query 'noted' "$ranked" 2>/dev/null | cut -f2)
[ "$best" = .agent/memory/c-changelog.md ] && ok 'an ending never turns one word into another' || bad "an ending never turns one word into another: $best"
"$here/scripts/memory.sh" new --slug timeout --title Timeout --hook sessions --fact 'The session timeout is 30 minutes.' "$ranked" >/dev/null
near=$("$here/scripts/memory.sh" new --slug expiry --title Expiry --hook expiry --fact 'Session timeouts are 10 minutes.' "$ranked")
printf '%s\n' "$near" | grep -qxF 'NEAR: memory/timeout.md says: The session timeout is 30 minutes.' && [ "$(printf '%s\n' "$near" | grep -c 'says:')" -eq 1 ] \
  && printf '%s\n' "$near" | tail -n 1 | grep -q '^written	expiry	' \
  && ok 'new names the existing fact its text resembles and still writes' || bad "new names the existing fact its text resembles and still writes: $near"

separator_memory="$node/.agent/memory/separator-body.md"
printf '\034.agent/memory/fabricated.md\n' >"$separator_memory"
printf '%s\n' 'unique separator needle' >>"$separator_memory"
if separator_found=$("$here/scripts/memory.sh" lookup --query 'unique separator needle' "$node" 2>/dev/null) \
  && printf '%s\n' "$separator_found" | awk -F '\t' '$2==".agent/memory/separator-body.md" {found=1} $2==".agent/memory/fabricated.md" {bad=1} END {exit !(found && !bad)}'; then
  ok 'canonical scan treats the old separator as file body text'
else
  bad 'canonical scan treats the old separator as file body text'
fi

tab_rule="$node/.agent/rules/control"
tab_rule="${tab_rule}$(printf '\t')path.md"
printf '%s\n' 'control path body' >"$tab_rule"
if "$here/scripts/memory.sh" lookup --query control "$node" >/dev/null 2>&1; then status=0; else status=$?; fi
[ "$status" -ne 0 ] && ok 'canonical lookup rejects paths its TSV interface cannot represent' || bad 'canonical lookup rejects paths its TSV interface cannot represent'
rm -f "$tab_rule"

outside="$tmp/outside-agent"
escaped="$tmp/escaped-node"
mkdir -p "$outside" "$escaped"
printf '%s\n' 'outside-only needle' >"$outside/purpose.md"
ln -s "$outside" "$escaped/.agent"
if "$here/scripts/memory.sh" lookup --query outside-only "$escaped" >/dev/null 2>&1; then status=0; else status=$?; fi
[ "$status" -ne 0 ] && ok 'canonical lookup refuses parent-directory symlink escapes' || bad 'canonical lookup refuses parent-directory symlink escapes'

ln -s "$outside" "$node/.agent/docs/linked-out"
printf '%s\n' '' '### `linked-out/purpose.md`' '- **Read when:** linked route' >>"$node/.agent/docs/architecture.md"
if "$here/scripts/memory.sh" lookup --query outside-only "$node" >/dev/null 2>"$tmp/outside.err"; then status=0; else status=$?; fi
[ "$status" -ne 0 ] && grep -q 'resolves outside the project: .agent/docs/linked-out/purpose.md.*then run this call again' "$tmp/outside.err" && ok 'canonical lookup refuses a routed doc whose folder links outside the project, and says so' || bad "canonical lookup refuses a routed doc whose folder links outside the project, and says so (rc=$status; $(cat "$tmp/outside.err"))"
awk '$0=="### `linked-out/purpose.md`" {drop=1; next} drop && /^- / {next} {drop=0; print}' "$node/.agent/docs/architecture.md" >"$node/.agent/docs/architecture.clean"
mv "$node/.agent/docs/architecture.clean" "$node/.agent/docs/architecture.md"
rm -f "$node/.agent/docs/linked-out"

printf '%s\n' '' '### `missing-routed.md`' '- **Read when:** missing route' '- **Sections:**' >>"$node/.agent/docs/architecture.md"
if "$here/scripts/memory.sh" lookup --query missing "$node" >/dev/null 2>&1; then status=0; else status=$?; fi
[ "$status" -ne 0 ] && ok 'canonical lookup does not turn a missing routed file into an empty success' || bad 'canonical lookup does not turn a missing routed file into an empty success'
awk 'BEGIN{drop=0} $0=="### `missing-routed.md`" {drop=1} drop && /^### `/ && $0!="### `missing-routed.md`" {drop=0} !drop {print}' "$node/.agent/docs/architecture.md" >"$node/.agent/docs/architecture.clean"
mv "$node/.agent/docs/architecture.clean" "$node/.agent/docs/architecture.md"

printf '%s\n' 'body from stdin' | "$here/scripts/memory.sh" new --slug stdin-fact --title Stdin --hook safe --file - "$node" >"$tmp/new.out"
[ "$(tail -1 "$tmp/new.out")" = "written	stdin-fact	$(git hash-object --no-filters -- "$node/.agent/memory/stdin-fact.md")" ] && ok 'memory new ends on its slug and version' || bad 'memory new ends on its slug and version'
"$here/scripts/memory.sh" supersede --slug stdin-fact --fact 'body from stdin' "$node" >"$tmp/new.out"
[ "$(tail -1 "$tmp/new.out")" = "superseded	stdin-fact	$(git hash-object --no-filters -- "$node/.agent/memory/stdin-fact.md")" ] && ok 'memory supersede ends on its slug and version' || bad 'memory supersede ends on its slug and version'
assert_file_has "$node/.agent/memory/stdin-fact.md" 'body from stdin' 'memory new safely reads standard input'
"$here/scripts/memory.sh" new --slug legacy-fact --title Legacy --hook compatible --fact 'legacy argument body' "$node" >/dev/null
assert_file_has "$node/.agent/memory/legacy-fact.md" 'legacy argument body' 'legacy memory --fact remains supported'
"$here/scripts/memory.sh" new --slug tickets --title Tickets --hook deploy --fact 'Track OPS-23 and OPS-230.' "$node" >/dev/null
for evidence in retained dropped; do
  case "$evidence" in
    retained) set -- --fact 'Track OPS-230.' ;;
    dropped) set -- --fact 'Retired.' --drop OPS-230 ;;
  esac
  if "$here/scripts/memory.sh" supersede --slug tickets "$@" "$node" >"$tmp/tickets" 2>&1; then status=0; else status=$?; fi
  [ "$status" -eq 1 ] && grep -qF 'would drop OPS-23,' "$tmp/tickets" && grep -qF 'Track OPS-23 and OPS-230.' "$node/.agent/memory/tickets.md" && ok "a longer $evidence ticket cannot erase OPS-23" || bad "a longer $evidence ticket cannot erase OPS-23"
done
"$here/scripts/memory.sh" new --slug deploy-host --title Host --hook deploy --fact 'Read settings.json for api.example.org.' "$node" >/dev/null
if "$here/scripts/memory.sh" supersede --slug deploy-host --fact 'Read dir/settings.json for secondary.api.example.org.' "$node" >"$tmp/host" 2>&1; then status=0; else status=$?; fi
[ "$status" -eq 1 ] && grep -qF 'would drop settings.json, api.example.org,' "$tmp/host" && ok 'a different path or host cannot preserve its suffix' || bad 'a different path or host cannot preserve its suffix'
chmod a-w "$node/.agent/memory.md"
if "$here/scripts/memory.sh" new --slug readonly-index --title Readonly --hook blocked --fact body "$node" >/dev/null 2>&1; then status=0; else status=$?; fi
chmod u+w "$node/.agent/memory.md"
[ "$status" -ne 0 ] && [ ! -e "$node/.agent/memory/readonly-index.md" ] && ok 'memory new respects a read-only index target' || bad 'memory new respects a read-only index target'
before=$(git hash-object --no-filters -- "$node/.agent/memory/stdin-fact.md")
if printf '%s\n' changed | "$here/scripts/memory.sh" supersede --slug stdin-fact --file - --expected stale "$node" >/dev/null 2>&1; then status=0; else status=$?; fi
after=$(git hash-object --no-filters -- "$node/.agent/memory/stdin-fact.md")
[ "$status" -eq 3 ] && [ "$before" = "$after" ] && ok 'stale memory supersede is refused atomically' || bad 'stale memory supersede is refused atomically'

syncdoc="$node/.agent/docs/sync-target.md"
printf '%s\n' '# Sync target' '' '## Visible' '' '```md' '## Hidden in fence' '```' >"$syncdoc"
chmod a-w "$node/.agent/docs/architecture.md"
if "$here/scripts/docs.sh" new --name readonly-route --read-when blocked "$node" >/dev/null 2>&1; then status=0; else status=$?; fi
chmod u+w "$node/.agent/docs/architecture.md"
[ "$status" -ne 0 ] && [ ! -e "$node/.agent/docs/readonly-route.md" ] && ok 'docs new respects a read-only routing target' || bad 'docs new respects a read-only routing target'
if "$here/scripts/docs.sh" sync --name sync-target "$node" >/dev/null 2>&1; then status=0; else status=$?; fi
[ "$status" -ne 0 ] && ok 'sync requires supplied text for a missing hook' || bad 'sync requires supplied text for a missing hook'
"$here/scripts/docs.sh" sync --name sync-target --read-when 'sync work' "$node" >/dev/null
assert_file_has "$node/.agent/docs/architecture.md" '- **Sections:** Visible' 'sync derives visible headings'
if grep -F -- '- **Sections:** Visible · Hidden in fence' "$node/.agent/docs/architecture.md" >/dev/null; then bad 'sync ignores headings inside code fences'; else ok 'sync ignores headings inside code fences'; fi
cp "$node/.agent/docs/architecture.md" "$node/.agent/docs/architecture.before"
printf '%s\n' '' '### `sync-target.md`' '- **Read when:** duplicate' '- **Sections:** duplicate' >>"$node/.agent/docs/architecture.md"
if "$here/scripts/docs.sh" sync --name sync-target "$node" >/dev/null 2>&1; then status=0; else status=$?; fi
[ "$status" -ne 0 ] && ok 'sync refuses ambiguous routing entries' || bad 'sync refuses ambiguous routing entries'
mv "$node/.agent/docs/architecture.before" "$node/.agent/docs/architecture.md"

# A bare sync reconciles every routed doc and carries on past one it refuses.
all="$tmp/sync-all"
mkdir -p "$all/.agent/docs/sub"
printf '%s\n' '<!-- Read when: one work -->' '# One' '' '## First' >"$all/.agent/docs/one.md"
printf '%s\n' '<!-- Read when: two work -->' '# Two' '' '## Second' >"$all/.agent/docs/sub/two.md"
printf '%s\n' '# Unrouted' >"$all/.agent/docs/unrouted.md"
printf '%s\n' '# Architecture' '<!-- Entries look like:' '### `example.md`' '-->' '' '```md' '### `fenced.md`' '```' '' '### `gone.md`' '- **Read when:** gone' '' '### `one.md`' '- **Read when:** stale' '' '### `sub/two.md`' '- **Read when:** stale' >"$all/.agent/docs/architecture.md"
"$here/scripts/docs.sh" sync "$all" >"$tmp/sync-all.out" 2>"$tmp/sync-all.err"; status=$?
[ "$status" -eq 1 ] && tail -1 "$tmp/sync-all.err" | grep -q '1 of the routed docs could not be synced' && grep -q 'gone.md is not a regular document' "$tmp/sync-all.err" && ok 'a bare sync reports the docs it refused' || bad 'a bare sync reports the docs it refused'
grep -qF -- '- **Read when:** one work' "$all/.agent/docs/architecture.md" && grep -qF -- '- **Sections:** Second' "$all/.agent/docs/architecture.md" && [ "$(grep -c '^synced' "$tmp/sync-all.out")" -eq 2 ] && ok 'a bare sync reconciles every other routed doc' || bad 'a bare sync reconciles every other routed doc'
if "$here/scripts/docs.sh" sync --name '' "$all" >/dev/null 2>&1; then status=0; else status=$?; fi
[ "$status" -ne 0 ] && ok 'sync refuses an empty --name' || bad 'sync refuses an empty --name'
if "$here/scripts/docs.sh" sync --read-when x "$all" >/dev/null 2>&1; then status=0; else status=$?; fi
[ "$status" -ne 0 ] && ok 'sync refuses --read-when without --name' || bad 'sync refuses --read-when without --name'

sync_body_before=$(git hash-object --no-filters -- "$syncdoc")
mv "$node/.agent/docs/architecture.md" "$node/.agent/docs/architecture.real"
ln -s architecture.real "$node/.agent/docs/architecture.md"
if "$here/scripts/docs.sh" sync --name sync-target "$node" >/dev/null 2>"$tmp/sync-symlink.err"; then status=0; else status=$?; fi
sync_body_after=$(git hash-object --no-filters -- "$syncdoc")
if [ "$status" -ne 0 ] && [ "$sync_body_before" = "$sync_body_after" ] && grep -q 'architecture.md is a symlink' "$tmp/sync-symlink.err"; then
  ok 'sync refuses an architecture symlink before changing the document'
else
  bad 'sync refuses an architecture symlink before changing the document'
fi
rm -f "$node/.agent/docs/architecture.md"
mv "$node/.agent/docs/architecture.real" "$node/.agent/docs/architecture.md"

printf '%s\n' '' '| Block | Path | Use when |' '| --- | --- | --- |' '| `old` | `src/old.ts` | old use |' >>"$node/.agent/docs/service-catalog.md"
printf '%s\n' old >"$node/src/old.ts"
printf '%s\n' new >"$node/src/new.ts"
"$here/scripts/docs.sh" catalog --catalog service-catalog --name newThing --path src/new.ts --when 'new work' "$node" >/dev/null
assert_file_has "$node/.agent/docs/service-catalog.md" '| `newThing` | `src/new.ts` | new work |' 'catalog inserts one structured row'
mkdir -p "$node/src/space dir"
printf '%s\n' spaced >"$node/src/space dir/file name.ts"
"$here/scripts/docs.sh" catalog --catalog service-catalog --name spacedThing --path 'src/space dir/file name.ts' --when 'space path work' "$node" >/dev/null
assert_file_has "$node/.agent/docs/service-catalog.md" '| `spacedThing` | `src/space dir/file name.ts` | space path work |' 'catalog accepts ordinary spaces in an existing project path'
"$here/scripts/docs.sh" catalog --catalog service-catalog --name newThing --path src/old.ts --when 'revised work' "$node" >/dev/null
[ "$(grep -c '^| `newThing` |' "$node/.agent/docs/service-catalog.md")" -eq 1 ] && grep -qF '| `newThing` | `src/old.ts` | revised work |' "$node/.agent/docs/service-catalog.md" && ok 'catalog updates exactly one existing key' || bad 'catalog updates exactly one existing key'
printf '%s\n' '| `newThing` | `src/new.ts` | duplicate |' >>"$node/.agent/docs/service-catalog.md"
if "$here/scripts/docs.sh" catalog --catalog service-catalog --name newThing --path src/new.ts --when x "$node" >/dev/null 2>&1; then status=0; else status=$?; fi
[ "$status" -ne 0 ] && ok 'catalog refuses duplicate keys' || bad 'catalog refuses duplicate keys'
if "$here/scripts/docs.sh" catalog --catalog service-catalog --name escape --path ../outside --when x "$node" >/dev/null 2>&1; then status=0; else status=$?; fi
[ "$status" -ne 0 ] && ok 'catalog refuses paths outside the project' || bad 'catalog refuses paths outside the project'
if "$here/scripts/docs.sh" catalog --catalog service-catalog --name 'bad|key' --path src/new.ts --when x "$node" >/dev/null 2>&1; then status=0; else status=$?; fi
[ "$status" -ne 0 ] && ok 'catalog refuses table escaping hazards' || bad 'catalog refuses table escaping hazards'

amb="$node/.agent/docs/ambiguous.md"
printf '%s\n' '| Symbol | Path | Use when |' '| --- | --- | --- |' '' '| Name | Path | Read when |' '| --- | --- | --- |' >"$amb"
if "$here/scripts/docs.sh" catalog --catalog ambiguous --name x --path src/new.ts --when x "$node" >/dev/null 2>&1; then status=0; else status=$?; fi
[ "$status" -ne 0 ] && ok 'catalog refuses ambiguous tables' || bad 'catalog refuses ambiguous tables'

"$here/scripts/docs.sh" rehook --name service-catalog --read-when 'ALL service work' "$node" >/dev/null
assert_file_has "$node/.agent/docs/service-catalog.md" '<!-- Read when: ALL service work -->' 'legacy docs rehook still works'
printf '%s\n' legacy | "$here/scripts/memory.sh" supersede --slug stdin-fact --file - --expected "$after" "$node" >/dev/null
assert_file_has "$node/.agent/memory/stdin-fact.md" legacy 'expected-version supersede succeeds at the current version'

race_fact="$node/.agent/memory/stdin-fact.md"
race_expected=$(git hash-object --no-filters -- "$race_fact")
race_bin="$tmp/race-bin"
mkdir -p "$race_bin"
cat >"$race_bin/date" <<'EOF'
#!/bin/sh
printf '%s\n' 'concurrent writer body' >"$RACE_FACT"
printf '%s\n' 2026-09-27
EOF
chmod +x "$race_bin/date"
if printf '%s\n' replacement | RACE_FACT="$race_fact" PATH="$race_bin:$PATH" "$here/scripts/memory.sh" supersede --slug stdin-fact --file - --expected "$race_expected" "$node" >/dev/null 2>&1; then status=0; else status=$?; fi
[ "$status" -eq 3 ] && grep -qF 'concurrent writer body' "$race_fact" && ok 'memory supersede rechecks expected immediately before replacement' || bad 'memory supersede rechecks expected immediately before replacement'

abs_node="$tmp/abs-node"
mkdir -p "$abs_node/.agent/rules/learned"
printf '%s\n' '# Purpose' '  indexes: generated' >"$abs_node/.agent/purpose.md"
printf '%s\n' '- [2026-01-01] Keep refund retry bounded absolute style. Trigger: refund work.' >"$abs_node/.agent/rules/learned/eeeeeeeeeeee.md"
abs_lookup=$(printf '%s\n' '- [2026-09-27] Keep refund retry bounded absolute style. Trigger: refund work.' | "$here/scripts/learn.sh" lookup --file - "$abs_node")
if printf '%s\n' "$abs_lookup" | awk -F '\t' -v want="$abs_node/.agent/rules/learned/eeeeeeeeeeee.md" 'NF!=3 {bad=1} $1=="duplicate" && $2==want {found=1} END{exit !(found && !bad)}'; then
  ok 'generated lookup returns exactly three root-prefixed fields under an absolute root'
else
  bad 'generated lookup returns exactly three root-prefixed fields under an absolute root'
fi

manual_abs_result=$(printf '%s\n' '- [2026-09-27] Keep refund retry bounded. Trigger: refund work.' | "$here/scripts/learn.sh" lookup --file - "$manual")
if printf '%s\n' "$manual_abs_result" | awk -F '\t' -v want="$manual/.agent/rules/learned.md" 'NF!=3 {bad=1} $1=="duplicate" && $2==want {found=1} END{exit !(found && !bad)}'; then
  ok 'manual lookup returns exactly three root-prefixed fields under an absolute root'
else
  bad 'manual lookup returns exactly three root-prefixed fields under an absolute root'
fi

rel_root_parent="$tmp/rel-root-parent"
mkdir -p "$rel_root_parent/rel-node/.agent/rules/learned"
printf '%s\n' '# Purpose' '  indexes: generated' >"$rel_root_parent/rel-node/.agent/purpose.md"
printf '%s\n' '- [2026-01-01] Keep refund retry bounded relative style. Trigger: refund work.' >"$rel_root_parent/rel-node/.agent/rules/learned/ffffffffffff.md"
rel_lookup=$(cd "$rel_root_parent" && printf '%s\n' '- [2026-09-27] Keep refund retry bounded relative style. Trigger: refund work.' | "$here/scripts/learn.sh" lookup --file - rel-node)
if printf '%s\n' "$rel_lookup" | awk -F '\t' 'NF!=3 {bad=1} $1=="duplicate" && $2=="rel-node/.agent/rules/learned/ffffffffffff.md" {found=1} END{exit !(found && !bad)}'; then
  ok 'generated lookup returns a root-prefixed path under a relative root'
else
  bad 'generated lookup returns a root-prefixed path under a relative root'
fi

unicode_doc="$node/.agent/docs/café notes.md"
printf '%s\n' '<!-- Read when: unicode work -->' '# Café Notes' '' '## Visible Section' >"$unicode_doc"
"$here/scripts/docs.sh" sync --name 'café notes' --read-when 'unicode work' "$node" >/dev/null
assert_file_has "$node/.agent/docs/architecture.md" '### `café notes.md`' 'sync accepts a routed filename with Unicode and a space'

names_node="$tmp/names-node"
mkdir -p "$names_node/.agent/docs" "$names_node/src"
printf '%s\n' '<!-- Read when: names work -->' '# Names Catalog' '' '| Symbol | Path | Use when |' '| --- | --- | --- |' >"$names_node/.agent/docs/names-catalog.md"
printf '%s\n' entry >"$names_node/src/entry.ts"
"$here/scripts/docs.sh" catalog --catalog names-catalog --name 'events$' --path src/entry.ts --when 'dollar name work' "$names_node" >/dev/null
assert_file_has "$names_node/.agent/docs/names-catalog.md" '| `events$` | `src/entry.ts` | dollar name work |' 'catalog accepts a catalog name containing $'
"$here/scripts/docs.sh" catalog --catalog names-catalog --name 'Human Block' --path src/entry.ts --when 'human block work' "$names_node" >/dev/null
assert_file_has "$names_node/.agent/docs/names-catalog.md" '| `Human Block` | `src/entry.ts` | human block work |' 'catalog accepts a human-readable block name with spaces'

# A rewrite or a retirement keeps the old text in the archive, byte for byte,
# and that copy never counts as a place the node still holds a name.
keep="$tmp/keep"
mkdir -p "$keep/.agent/rules/learned" "$keep/.agent/memory"
printf '%s\n' '# Purpose' '  indexes: manual' >"$keep/.agent/purpose.md"
printf '%s\n' '# Contract' >"$keep/.agent/rules/contract.md"
printf '%s\n' '# Memory' >"$keep/.agent/memory.md"
only_copy() { # kind, expected file: the one archived copy of that kind holds the expected bytes
  set -- "$2" "$keep/.agent/archive/replaced/$1"/*.md
  [ "$#" -eq 2 ] && cmp -s "$1" "$2"
}
"$here/scripts/memory.sh" new --slug owner --title Owner --hook 'ownership' --fact 'The platform group owns refundPayment and deploys after lunch.' "$keep" >/dev/null
cp "$keep/.agent/memory/owner.md" "$tmp/owner.v1"
"$here/scripts/memory.sh" supersede --slug owner --fact 'The billing group owns refundPayment.' "$keep" >"$tmp/keep.out"
only_copy memory "$tmp/owner.v1" && ok 'supersede keeps the replaced fact in the archive' || bad 'supersede keeps the replaced fact in the archive'
kept=$(sed -n 's/.* kept the old text at \([^ ]*\.md\)\..*/\1/p' "$tmp/keep.out")
[ -n "$kept" ] && cmp -s "$tmp/owner.v1" "$keep/$kept" && ok 'supersede names the archived copy' || bad 'supersede names the archived copy'
if "$here/scripts/memory.sh" supersede --slug owner --fact 'The billing group owns it.' "$keep" >/dev/null 2>"$tmp/keep.err"; then status=0; else status=$?; fi
[ "$status" -eq 1 ] && grep -qF 'would drop refundPayment' "$tmp/keep.err" && ok 'an archived copy does not let a later supersede drop a name' || bad 'an archived copy does not let a later supersede drop a name'

printf '%s\n' '- [2026-01-01] Paint the kerb before launch.' >"$tmp/rule.v1"
printf '%s\n' '- [2026-01-02] Paint every kerb the day before launch.' >"$tmp/rule.v2"
cp "$tmp/rule.v1" "$keep/.agent/rules/learned/dddddddddddd.md"
"$here/scripts/learn.sh" revise dddddddddddd --file "$tmp/rule.v2" --expected "$(git hash-object --no-filters -- "$tmp/rule.v1")" "$keep" >/dev/null 2>&1
only_copy learned "$tmp/rule.v1" && ok 'revise keeps the replaced rule in the archive' || bad 'revise keeps the replaced rule in the archive'
rm -rf "$keep/.agent/archive/replaced/learned"
"$here/scripts/learn.sh" retire dddddddddddd --expected "$(git hash-object --no-filters -- "$tmp/rule.v2")" --enforced-by .agent/rules/contract.md "$keep" >/dev/null 2>&1
only_copy learned "$tmp/rule.v2" && ok 'retire keeps the removed rule in the archive' || bad 'retire keeps the removed rule in the archive'

# With no room for the copy, each writer refuses and changes nothing.
rm -rf "$keep/.agent/archive" && : >"$keep/.agent/archive"
cp "$keep/.agent/memory/owner.md" "$tmp/owner.before"
cp "$tmp/rule.v2" "$keep/.agent/rules/learned/dddddddddddd.md"
rule_version=$(git hash-object --no-filters -- "$tmp/rule.v2")
for writer in supersede revise retire; do
  case "$writer" in
  supersede) set -- memory.sh supersede --slug owner --fact 'Nobody owns refundPayment.' ;;
  revise) set -- learn.sh revise dddddddddddd --file "$tmp/rule.v1" --expected "$rule_version" ;;
  retire) set -- learn.sh retire dddddddddddd --expected "$rule_version" --enforced-by .agent/rules/contract.md ;;
  esac
  script=$1; shift
  if "$here/scripts/$script" "$@" "$keep" >/dev/null 2>"$tmp/keep.err"; then status=0; else status=$?; fi
  [ "$status" -ne 0 ] && grep -qF 'in the archive' "$tmp/keep.err" && cmp -s "$tmp/owner.before" "$keep/.agent/memory/owner.md" && cmp -s "$tmp/rule.v2" "$keep/.agent/rules/learned/dddddddddddd.md" \
    && ok "$writer refuses when the old text cannot be archived" || bad "$writer refuses when the old text cannot be archived"
done

printf '1..%d\n' "$n"
[ "$failed" -eq 0 ]
