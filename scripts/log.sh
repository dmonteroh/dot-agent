#!/usr/bin/env bash

set -u

selfdir=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
[ -f "$selfdir/runtime.sh" ] || { echo 'log.sh: runtime.sh is missing. Update this node with node.sh update from the dot-agent repository' >&2; exit 1; }
# shellcheck source=runtime.sh
. "$selfdir/runtime.sh"

SUMMARY_MAX_WORDS=25
LOG_INCLUDE_BRANCH=false

usage() {
  cat <<'EOF'
Usage: log.sh [--print-entry] --tool <name, no parentheses> --area <name, no parentheses> --verify <pass|fail|n/a> --summary "…" [--session <id>] [root]

root defaults to . — appends to <root>/.agent/session-log.md
--session stamps the id a runtime adapter supplies, the same id capture.sh --id takes.
Use checkpoint.sh with a passing receipt to publish a pass entry.
EOF
}

refuse() { da_refuse "$@"; exit $?; }
refuse_usage() { usage >&2; refuse "$@"; }

tool=""
area=""
verify=""
summary=""
session=""
root="."
print_entry=0

need_value() {
  case "${2-}" in
  --tool|--area|--verify|--summary|--session)
    refuse_usage "$1 needs a value, got the flag $2" "Pass a value after $1" ;;
  esac
  if [ $# -lt 2 ]; then
    refuse_usage "$1 needs a value" "Pass a value after $1"
  fi
}

while [ $# -gt 0 ]; do
  case "$1" in
  --print-entry)
    print_entry=1; shift ;;
  --version)
    echo 'dot-agent log 6.3'; exit 0 ;;
  --tool)
    need_value "$@"
    tool="$2"; shift 2 ;;
  --area)
    need_value "$@"
    area="$2"; shift 2 ;;
  --verify)
    need_value "$@"
    verify="$2"; shift 2 ;;
  --summary)
    need_value "$@"
    summary="$2"; shift 2 ;;
  --session)
    need_value "$@"
    session="$2"; shift 2 ;;
  -h | --help)
    usage; exit 0 ;;
  --*)
    refuse_usage "unknown flag: $1" 'Pass only the flags listed above' ;;
  *)
    root="$1"; shift ;;
  esac
done

if [ -z "$tool" ] || [ -z "$area" ] || [ -z "$verify" ] || [ -z "$summary" ]; then
  refuse_usage '--tool, --area, --verify, and --summary are all required' 'Run this call again with all four'
fi
# A linked worktree's entry goes to the main checkout's log.
root=$(da_record_root "$root") || exit 1

case "$verify" in
pass | fail | n/a) ;;
*)
  refuse "--verify must be pass, fail, or n/a (got '$verify')" 'Run this call again with one of those' ;;
esac

summary_lc=$(printf '%s' "$summary" \
  | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')
case "$summary_lc" in
*verify:*)
  refuse "--summary must not contain 'verify:', because the entry already carries one verify tag" 'State the outcome in words and run this call again' ;;
esac

conf="$root/.agent/scripts/log.conf"
conf_get() { sed -n "s/^$1=//p" "$conf" 2>/dev/null | head -n 1 | sed 's/[[:space:]]*$//'; }
if [ -f "$conf" ]; then
  v=$(conf_get SUMMARY_MAX_WORDS)
  if [ -n "$v" ]; then
    case "$v" in
    *[!0-9]*)
      refuse "log.conf SUMMARY_MAX_WORDS=$v is not a whole number" 'Fix that line in .agent/scripts/log.conf, which takes digits only with no inline comment and no units, then run this call again' ;;
    esac
    SUMMARY_MAX_WORDS="$v"
  fi
  v=$(conf_get LOG_INCLUDE_BRANCH)
  if [ -n "$v" ]; then
    case "$v" in
    true | false) LOG_INCLUDE_BRANCH="$v" ;;
    *)
      refuse "log.conf LOG_INCLUDE_BRANCH=$v is not true or false" 'Fix that line in .agent/scripts/log.conf, with no inline comment, then run this call again' ;;
    esac
  fi
fi

nl='
'
case "$tool$area$summary" in
*"$nl"*)
  refuse '--tool, --area, and --summary must be single-line' 'Remove the line breaks and run this call again' ;;
esac
case "$tool$area" in
*"("* | *")"*)
  refuse '--tool and --area must not contain parentheses, because they become the (tool) and (area) tags' 'Remove them and run this call again' ;;
esac
# The rule capture.sh applies to the same adapter-supplied id. It also keeps
# spaces, line breaks, and parentheses out of the entry.
if [ -n "$session" ]; then
  case "$session" in
  *[!A-Za-z0-9_.-]* | . | ..)
    refuse "--session must hold only letters, digits, '.', '_', and '-' (got '$session')" 'Pass the id the runtime adapter supplied, or drop --session, and run this call again' ;;
  esac
  [ "${#session}" -le 128 ] || refuse '--session is over 128 characters' 'Pass the id the runtime adapter supplied, or drop --session, and run this call again'
fi
case "$summary" in
*[![:space:]]*) ;;
*)
  refuse '--summary must not be blank' 'State the task and its outcome and run this call again' ;;
esac

summary_words=$(printf '%s' "$summary" \
  | awk '{
      n = 0
      for (i = 1; i <= NF; i++) {
        t = $i
        gsub(/[-|\/]/, "", t)
        gsub(/—/, "", t)
        gsub(/–/, "", t)
        gsub(/·/, "", t)
        if (t != "") n++
      }
      print n
    }')
if [ "$summary_words" -gt "$SUMMARY_MAX_WORDS" ]; then
  over=$((summary_words - SUMMARY_MAX_WORDS))
  noun=words
  [ "$over" -ne 1 ] || noun=word
  refuse "--summary is $summary_words words, over the $SUMMARY_MAX_WORDS-word ceiling" "Shorten it by $over $noun and run this call again"
fi

log="$root/.agent/session-log.md"
if [ ! -f "$log" ] && ! da_private_unmade "$root/.agent" session-log.md && [ ! -f "$log" ]; then
  refuse "$log does not exist, and log.sh writes only to an initialized node" 'Pass the folder that holds .agent/ as the last argument'
fi

date_stamp=$(date +%Y-%m-%d)
branch=""
if [ "$LOG_INCLUDE_BRANCH" = "true" ]; then
  branch=$(git -C "$root" symbolic-ref --short -q HEAD 2>/dev/null || true)
fi
stamps=""
[ -z "$branch" ] || stamps=" branch: $branch."
[ -z "$session" ] || stamps="$stamps session: $session."
entry=$(printf -- '- [%s] (%s) %s (%s).%s verify: %s.' "$date_stamp" "$tool" "$summary" "$area" "$stamps" "$verify")

if [ "$print_entry" -eq 1 ]; then
  printf '%s\n' "$entry"
  exit 0
fi
[ "$verify" != pass ] || refuse 'a direct write cannot record a pass' 'Use checkpoint.sh with --checks <name> or --verification <receipt id>'
state=$(da_state_dir "$root") || exit 1
log_lock="$state/checkpoint.lock"
da_lock_wait "$log_lock" || exit 1
trap 'da_unlock "$log_lock"' EXIT
[ -f "$log" ] || da_make_private "$root/.agent" session-log.md || refuse 'could not create .agent/session-log.md' 'Check that .agent/ is writable, then run this call again'
printf '%s\n' "$entry" >>"$log" || refuse 'could not append the entry' 'Check that .agent/session-log.md is writable, then run this call again'

echo "log.sh: appended session-log entry for $date_stamp"
exit 0
