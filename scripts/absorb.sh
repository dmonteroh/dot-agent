#!/usr/bin/env bash
set -u
export LC_ALL=C
unset CDPATH
selfdir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 2
# shellcheck source=runtime.sh
. "$selfdir/runtime.sh"

usage() {
  cat <<'EOF'
Usage: absorb.sh mark [root]
       absorb.sh records --from <worker-root> [root]
       absorb.sh docs --from <worker-root> [root]

Merges what a worker wrote into its own copy of the node back into the main
node. root defaults to . — the project root holding .agent/.

mark runs in the worker's checkout when the orchestrator dispatches it, and
records the size and hash of every node file as the worker's base.
records applies the worker's experience records: entries appended to
session-log.md, memory.md, and a manual-mode rules/learned.md, and new or
superseded files under memory/ and rules/learned/. Run it when each attempt
ends, failed and discarded attempts included.
docs applies code-coupled writes: purpose.md, rules/*.md other than
learned.md, and docs/. Run it when the worker's code is integrated.

A file is applied only when the main node has not changed it since the
worker's base; otherwise it is a conflict and stays as the main node has it.
A doc's Checked stamp is dropped unless the main checkout's HEAD contains the
stamped commit, so a doc integrated by cherry-pick arrives unchecked.
Removals are reported, never applied. A fact or learned record the merge
replaces stays in the main node's archive/replaced/. Output is one TSV line
per decision: applied, duplicate, conflict, or not-applied, then the path.
A worker whose .agent is a symlink to the main node shares it: its writes
are already in the main node, so every action prints one shared line naming
the node and changes nothing.
Exit 0 when nothing conflicted, 3 when something did, 2 on refusal.
EOF
}

action="${1:-}"
case "$action" in
-h | --help) usage; exit 0 ;;
mark | records | docs) shift ;;
*) usage >&2; exit 2 ;;
esac
from=""
root="."
while [ $# -gt 0 ]; do
  case "$1" in
  --from) [ $# -ge 2 ] || { usage >&2; exit 2; }; from="$2"; shift 2 ;;
  -h | --help) usage; exit 0 ;;
  --*) echo "absorb.sh: unknown flag: $1" >&2; usage >&2; exit 2 ;;
  *) root="$1"; shift ;;
  esac
done

root=$(da_root "$root") || exit 2
[ -f "$root/.agent/purpose.md" ] || { echo "absorb.sh: no node manifest at $root/.agent/purpose.md" >&2; exit 2; }

hash_file() { git hash-object --no-filters -- "$1"; }
file_size() { wc -c <"$1" | tr -d '[:space:]'; }
prefix_hash() { head -c "$2" "$1" | git hash-object --stdin; }
manifest_field() { grep -m1 "^  $2:" "$1/.agent/purpose.md" | sed -E "s/^[[:space:]]*$2:[[:space:]]*\"?([^\"[:space:]]*)\"?.*/\\1/"; }

# Node files a worker may write, relative to <root>/.agent. Scripts, confs,
# indexes, archive/, and private state never travel.
node_snapshot() (
  set -o pipefail
  cd "$1/.agent" || exit 2
  # The ./ prefix distinguishes a file from wc's batch total, even for
  # names with spaces. The base is a tab-separated, one-file-per-line table.
  sizes=$(find . \( -path ./.state -o -path ./scripts -o -path ./indexes -o -path ./archive \) -prune \
    -o -type f -name '*.md' -exec wc -c {} + | awk '
      /^[[:space:]]*[0-9]+[[:space:]]+total$/ { next }
      {
        size = $1
        if (!sub(/^[[:space:]]*[0-9]+[[:space:]]+\.\//, "") || /[[:cntrl:]]/) exit 1
        print $0 "\t" size
      }
    ' | sort -t $'\t' -k1,1) || exit 2
  hashes=$(printf '%s\n' "$sizes" | cut -f1 | awk '{ print ENVIRON["PWD"] "/" $0 }' | git hash-object --no-filters --stdin-paths) || exit 2
  printf '%s\n--\n%s\n' "$sizes" "$hashes" | awk '
    $0 == "--" { hashing = 1; next }
    !hashing { row[++n] = $0; next }
    { print row[++i] "\t" $0 }
    END { if (!n || n != i) exit 1 }
  '
)

# A worker whose .agent links to the main checkout's node writes that node
# directly, under its locks, so there is no copy to mark or merge.
if [ "$action" = mark ]; then
  if da_node_shared "$root"; then
    printf 'shared\t%s\n' "$(da_node_dir "$root")"
    exit 0
  fi
  state=$(da_state_dir "$root") || exit 2
  base_tmp=$(mktemp "$state/.absorb-base.XXXXXX") || exit 2
  node_snapshot "$root" >"$base_tmp" && mv -f "$base_tmp" "$state/absorb-base.tsv" || {
    rm -f "$base_tmp"
    da_refuse "could not mark the worker node" "Check Markdown file permissions and remove control characters from paths" 2 || exit
  }
  printf 'marked\t%s\n' "$(wc -l <"$state/absorb-base.tsv" | tr -d '[:space:]')"
  exit 0
fi

[ -n "$from" ] || { echo "absorb.sh: $action requires --from <worker-root>" >&2; usage >&2; exit 2; }
from=$(da_root "$from") || exit 2
[ "$from" != "$root" ] || { echo "absorb.sh: --from names the main node itself" >&2; exit 2; }
[ -f "$from/.agent/purpose.md" ] || { echo "absorb.sh: no node manifest at $from/.agent/purpose.md" >&2; exit 2; }
main_node_dir=$(da_node_dir "$root") || exit 2
from_node_dir=$(da_node_dir "$from") || exit 2
if [ "$from_node_dir" = "$main_node_dir" ]; then
  printf 'shared\t%s\n' "$main_node_dir"
  exit 0
fi
base="$from/.agent/.state/absorb-base.tsv"
[ -f "$base" ] || { echo "absorb.sh: $from has no absorb base — run absorb.sh mark in the worker checkout when it is dispatched" >&2; exit 2; }
main_version=$(manifest_field "$root" version)
worker_version=$(manifest_field "$from" version)
[ "$main_version" = "$worker_version" ] || {
  echo "absorb.sh: worker node is version $worker_version, main node is $main_version — absorb only between nodes of one version" >&2; exit 2; }

snapshot=$(node_snapshot "$from") \
  || da_refuse "could not read the worker node" "Check Markdown file permissions and remove control characters from paths" 2 || exit
if printf '%s\n' "$snapshot" | cmp -s - "$base"; then exit 0; fi

# The same locks log.sh, memory.sh, and learn.sh take, so no writer runs
# against the main node while a worker's node merges into it.
state=$(da_state_dir "$root") || exit 2
locks=()
tmp=""
cleanup() {
  local held
  [ -z "$tmp" ] || rm -f "$tmp" "$tmp.line"
  for held in "${locks[@]+"${locks[@]}"}"; do da_unlock "$held"; done
}
trap cleanup EXIT
take_lock() { da_lock_wait "$1" || exit 2; locks+=("$1"); }
take_lock "$state/checkpoint.lock"
take_lock "$state/memory.lock"
[ ! -d "$root/.agent/rules/learned" ] || take_lock "$root/.agent/rules/learned/.learn-writer.lock"
tmp=$(mktemp "$state/.absorb.XXXXXX") || exit 2

conflicts=0
rules_changed=0
main_node="$root/.agent"
worker_node="$from/.agent"
indexes=$(manifest_field "$root" indexes)
learned_dir_active=0
[ -n "$(find "$main_node/rules/learned" -type f -name '*.md' -print -quit 2>/dev/null)" ] && learned_dir_active=1

base_of() { awk -F '\t' -v p="$1" '$1 == p { print $2 "\t" $3; exit }' "$base"; }
report() { printf '%s\t%s\n' "$1" "$2"; }
conflict() { conflicts=$((conflicts + 1)); printf 'conflict\t%s\t%s\n' "$1" "$2"; }

# A worker that only appended to a file left the base bytes as they were.
appended_tail() { # rel → writes the appended bytes to $tmp; 1 = no tail, 2 = not append-only
  local rel="$1" b size hash
  b=$(base_of "$rel")
  [ -f "$worker_node/$rel" ] || return 1
  if [ -z "$b" ]; then cp "$worker_node/$rel" "$tmp"; return 0; fi
  size=${b%%$'\t'*}; hash=${b#*$'\t'}
  [ "$(file_size "$worker_node/$rel")" -gt "$size" ] || { [ "$(hash_file "$worker_node/$rel")" = "$hash" ] && return 1; return 2; }
  [ "$(prefix_hash "$worker_node/$rel" "$size")" = "$hash" ] || return 2
  tail -c +"$((size + 1))" "$worker_node/$rel" >"$tmp"
}

append_to_main() { # rel, file holding lines to add
  local target="$main_node/$1"
  if [ -s "$target" ] && [ -n "$(tail -c 1 "$target")" ]; then printf '\n' >>"$target"; fi
  cat "$2" >>"$target"
}

absorb_appended() { # rel — appends each new line the main file does not already hold
  local rel="$1" added="" line rc
  appended_tail "$rel"; rc=$?
  [ "$rc" -ne 1 ] || return 0
  if [ "$rc" -eq 2 ]; then conflict "$rel" "the worker rewrote earlier entries, not only appended"; return 0; fi
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    if [ -f "$main_node/$rel" ] && grep -qxF -- "$line" "$main_node/$rel"; then continue; fi
    if [ "${learned_dedupe:-0}" -eq 1 ] && [ "${line#- [}" != "$line" ]; then
      printf '%s\n' "$line" >"$tmp.line"
      if is_learned_duplicate "$tmp.line"; then rm -f "$tmp.line"; report duplicate "$rel: ${line:0:80}"; continue; fi
      rm -f "$tmp.line"
    fi
    added="$added$line"$'\n'
  done <"$tmp"
  [ -n "$added" ] || return 0
  printf '%s' "$added" >"$tmp"
  append_to_main "$rel" "$tmp"
  report applied "$rel"
}

# A doc's Checked stamp names the commit its cited code was read at. A worker
# stamps at its own HEAD, and an integration by cherry-pick or rebase copies
# that commit instead of bringing it, so in the main checkout the stamp would
# report every later change as stale, or name no commit at all once the
# worker's branch is gone. The doc arrives unchecked instead, unless the main
# checkout's HEAD already contains the stamped commit.
stamp_line_of() { # file → the line number of its Checked stamp in the first five lines, or nothing
  head -n 5 "$1" | grep -n '^<!-- Checked: .* -->$' | head -n 1 | cut -d: -f1
}
stamp_held() { # stamp → 0 when it names a commit the main checkout's HEAD contains
  case "$1" in '' | *[!0123456789abcdef]*) return 1 ;; esac
  git -C "$root" merge-base --is-ancestor "$1^{commit}" HEAD 2>/dev/null
}

absorb_file() { # rel — a whole-file record or doc
  local rel="$1" b bhash whash ahash mhash at="" stamp="" note=""
  b=$(base_of "$rel")
  whash=$(hash_file "$worker_node/$rel")
  bhash=${b#*$'\t'}
  [ -z "$b" ] || [ "$whash" != "$bhash" ] || return 0
  # $tmp gets the form the main node receives: the worker's file, less a stamp
  # the main checkout does not hold. head and tail copy the rest byte for byte.
  case "$rel" in docs/*) at=$(stamp_line_of "$worker_node/$rel") ;; esac
  if [ -n "$at" ]; then
    stamp=$(sed -n "${at}s/^<!-- Checked: \\(.*\\) -->\$/\\1/p" "$worker_node/$rel")
    if stamp_held "$stamp"; then at=""; fi
  fi
  if [ -n "$at" ]; then
    { [ "$at" -eq 1 ] || head -n "$((at - 1))" "$worker_node/$rel"; tail -n +"$((at + 1))" "$worker_node/$rel"; } >"$tmp" \
      || { conflict "$rel" "could not drop its Checked stamp"; return 0; }
    note="dropped its Checked stamp $stamp, a commit the main checkout's HEAD does not contain. Re-read the code it cites, then restamp it with docs.sh check"
  else
    cp "$worker_node/$rel" "$tmp" || { conflict "$rel" "could not read it"; return 0; }
  fi
  ahash=$(hash_file "$tmp")
  if [ -f "$main_node/$rel" ]; then
    mhash=$(hash_file "$main_node/$rel")
    # Git may already have carried the worker's file, stamp and all.
    [ "$mhash" != "$ahash" ] && [ "$mhash" != "$whash" ] || return 0
    if [ -z "$b" ]; then conflict "$rel" "the main node created a different file with this name"; return 0; fi
    if [ "$mhash" != "$bhash" ]; then conflict "$rel" "the main node changed it since the worker's base"; return 0; fi
  elif [ -n "$b" ]; then
    conflict "$rel" "the main node removed it since the worker's base"; return 0
  fi
  if [ -f "$main_node/$rel" ]; then
    case "$rel" in
    memory/*) da_keep_replaced "$main_node" memory "$main_node/$rel" >/dev/null ;;
    rules/learned/*) da_keep_replaced "$main_node" learned "$main_node/$rel" >/dev/null ;;
    esac || { conflict "$rel" "could not keep the main node's text. Check that .agent/archive/ is writable, then run this call again"; return 0; }
  fi
  mkdir -p "$(dirname "$main_node/$rel")" && mv -f "$tmp" "$main_node/$rel" \
    || { conflict "$rel" "could not write it"; return 0; }
  tmp=$(mktemp "$state/.absorb.XXXXXX") || exit 2
  case "$rel" in rules/* | docs/*) rules_changed=1 ;; esac
  if [ -n "$note" ]; then printf 'applied\t%s\t%s\n' "$rel" "$note"; else report applied "$rel"; fi
}

report_removals() { # glob-free prefix filter as an awk regex
  awk -F '\t' -v re="$1" '$1 ~ re { print $1 }' "$base" | while IFS= read -r rel; do
    [ -e "$worker_node/$rel" ] || printf 'not-applied\t%s\tthe worker removed it; retire or delete it from the main node if that was intended\n' "$rel"
  done
}

is_learned_duplicate() { # file holding one candidate rule
  "$main_node/scripts/learn.sh" lookup --file "$1" "$root" 2>/dev/null | grep -q '^duplicate'
}

worker_files=$(printf '%s\n' "$snapshot" | awk -F '\t' 'FILENAME != "-" { hash[$1] = $3; next } hash[$1] != $3 { print $1 }' "$base" -) || exit 2
if [ "$action" = records ]; then
  absorb_appended session-log.md
  absorb_appended memory.md
  while IFS= read -r rel; do absorb_file "$rel"; done < <(printf '%s\n' "$worker_files" | grep '^memory/')
  if [ "$learned_dir_active" -eq 1 ] || [ "$indexes" = generated ]; then
    while IFS= read -r rel; do
      if [ -z "$(base_of "$rel")" ] && [ ! -e "$main_node/$rel" ] && is_learned_duplicate "$worker_node/$rel"; then
        report duplicate "$rel"; continue
      fi
      absorb_file "$rel"
    done < <(printf '%s\n' "$worker_files" | grep '^rules/learned/')
  else
    learned_dedupe=1 absorb_appended rules/learned.md
  fi
  report_removals '^(memory/|rules/learned/)'
else
  while IFS= read -r rel; do absorb_file "$rel"; done \
    < <(printf '%s\n' "$worker_files" | grep -E '^(purpose\.md|rules/[^/]+\.md|docs/)' | grep -vx 'rules/learned.md')
  report_removals '^(rules/[^/]+\.md|docs/)'
fi

if [ "$rules_changed" -eq 1 ] && [ "$indexes" = generated ] && [ -x "$main_node/scripts/index.sh" ]; then
  index_err=$("$main_node/scripts/index.sh" ensure --root "$root" 2>&1 >/dev/null) \
    || printf 'not-applied\t.agent/indexes\tindex.sh ensure failed after the merge; run it by hand\n'
  printf '%s\n' "$index_err" | grep 'kept a copy at' >&2
fi
[ "$conflicts" -eq 0 ] || exit 3
exit 0
