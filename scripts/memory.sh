#!/usr/bin/env bash

set -u
export LC_ALL=C
unset CDPATH

selfdir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
[ -f "$selfdir/runtime.sh" ] || { echo 'memory.sh: runtime.sh is missing. Update this node with node.sh update from the dot-agent repository' >&2; exit 1; }
# shellcheck source=runtime.sh
. "$selfdir/runtime.sh"

usage() {
  cat <<'EOF'
Usage: memory.sh lookup --query <text> [--project] [--limit <n>] [root]
       memory.sh new --slug <slug> --title <title> --hook <hook> (--fact "…" | --file <path|->) [--scope <project|package|root>] [--type <fact|reference>] [root]
       memory.sh supersede --slug <slug> (--fact "…" | --file <path|->) [--expected <digest>] [--drop <value>]... [--scope <project|package|root>] [--type <fact|reference>] [root]

root defaults to . — scope defaults to project, type to fact. new writes
<root>/.agent/memory/<slug>.md and indexes it in <root>/.agent/memory.md.
supersede rewrites an existing fact file's body, restamps its date, and
leaves the index line alone. The old text stays in
<root>/.agent/archive/replaced/memory/. It refuses to drop a path, URL, id,
constant, date, flag, or code name that no other node file holds, unless
--drop names it as no longer true. A dropped number is reported, not refused. The next
checkpoint lists both for the report.
EOF
}

refuse() { da_refuse "$@"; exit $?; }
refuse_usage() { usage >&2; refuse "$@"; }

need_value() {
  case "${2-}" in
  --slug|--title|--hook|--fact|--file|--expected|--drop|--scope|--type|--query|--limit)
    refuse_usage "$1 needs a value, got the flag $2" "Pass a value after $1" ;;
  esac
  if [ $# -lt 2 ]; then
    refuse_usage "$1 needs a value" "Pass a value after $1"
  fi
}

# terms(s, a) adds the searchable words of s to the array a.
terms_awk="$(da_stem_awk)"'
  function terms(s,a,   n,i,t) {
    s=tolower(s); gsub(/[^abcdefghijklmnopqrstuvwxyz0123456789_.\/-]+/," ",s)
    n=split(s,t," ")
    for(i=1;i<=n;i++) {
      gsub(/^[.\/-]+|[.\/-]+$/,"",t[i])
      if(length(t[i])>2 && t[i] !~ /^(the|and|for|with|from|this|that|when|read|how|what|why|where|which|who|does|did|you|our|are|was|were|can|could|would|should|please|get|its|not|has|have|had|but)$/) a[stem(t[i])]=1
    }
  }
'

body_tmp=""
lookup_list=""
lookup_hits=""
cleanup() {
  [ -n "$body_tmp" ] && rm -f "$body_tmp"
  [ -n "$lookup_list" ] && rm -f "$lookup_list"
  [ -n "$lookup_hits" ] && rm -f "$lookup_hits" "$lookup_hits.raw"
}
trap cleanup EXIT

read_body() {
  body_tmp=$(mktemp "${TMPDIR:-/tmp}/memory-body.XXXXXX") || {
    refuse "could not create a temporary body file" "Check that the temporary folder is writable, then run this call again"
  }
  if [ "$1" = - ]; then
    cat >"$body_tmp" || refuse "could not create or read a temporary file" "Check that the temporary folder is writable, then run this call again"
  elif [ -f "$1" ]; then
    cat "$1" >"$body_tmp" || refuse "could not create or read a temporary file" "Check that the temporary folder is writable, then run this call again"
  else
    refuse "--file $1 does not exist" "Pass an existing file, or --file - with the body on stdin"
  fi
}

digest_file() {
  git hash-object --no-filters -- "$1"
}

# grep reads a newline as a line break, not a control character, so the
# builtin match only decides when grep has to run.
has_cntrl() {
  case "$1" in
  *[[:cntrl:]]*) printf '%s' "$1" | grep -q '[[:cntrl:]]' ;;
  *) return 1 ;;
  esac
}

# Files arrive a folder at a time, so each folder is resolved once.
lookup_parent_dir=""
lookup_parent_phys=""
lookup_add() {
  la_rel="$1"
  la_file="$2"
  if has_cntrl "$la_rel$la_file"; then
    da_refuse "canonical lookup path contains a control character and cannot be represented safely" "Rename that file, then run this call again"
    return 1
  fi
  if [ ! -e "$la_file" ] && [ ! -L "$la_file" ]; then
    return 0
  fi
  if [ ! -f "$la_file" ] || [ -L "$la_file" ]; then
    da_refuse "canonical lookup path is not a regular non-symlink file: $la_rel" "Replace it with a regular file, then run this call again"
    return 1
  fi
  la_dir="${la_file%/*}"
  if [ "$la_dir" != "$lookup_parent_dir" ]; then
    lookup_parent_phys=$(cd "$la_dir" 2>/dev/null && pwd -P) || {
      da_refuse "cannot resolve canonical lookup parent for $la_rel" "Check that its folder exists and is readable, then run this call again"
      return 1
    }
    lookup_parent_dir="$la_dir"
  fi
  la_parent="$lookup_parent_phys"
  la_inside=0
  case "$la_parent" in
  "$lookup_root_phys"|"$lookup_root_phys"/*) la_inside=1 ;;
  esac
  # An empty node pattern would match every absolute path, so test it only when set.
  if [ "$la_inside" = 0 ] && [ -n "$lookup_node_phys" ]; then
    case "$la_parent" in
    "$lookup_node_phys"|"$lookup_node_phys"/*) la_inside=1 ;;
    esac
  fi
  if [ "$la_inside" = 0 ]; then
    da_refuse "canonical lookup path resolves outside the project: $la_rel" "Move it inside the project or remove the link, then run this call again"
    return 1
  fi
  printf '%s\t%s\n' "$la_rel" "$lookup_root_phys/$la_rel" >>"$lookup_list" || return 1
}

lookup_routed_docs() {
  lr_arch="$1/.agent/docs/architecture.md"
  [ -e "$lr_arch" ] || [ -L "$lr_arch" ] || return 0
  lookup_add ".agent/docs/architecture.md" "$lr_arch" || return 1
  lr_names=$(mktemp "${TMPDIR:-/tmp}/memory-routed-docs.XXXXXX") || return 1
  if ! awk '
    /<!--/ && /-->/ { next }
    /<!--/ { incm=1; next }
    incm { if ($0 ~ /-->/) incm=0; next }
    /^### / {
      if ($0 !~ /^### `.*`[[:space:]]*$/) exit 2
      p=$0; sub(/^### `/, "", p); sub(/`[[:space:]]*$/, "", p)
      if (!seen[p]++) print p
    }
  ' "$lr_arch" >"$lr_names"; then
    rm -f "$lr_names"
    da_refuse "could not read routed docs from $lr_arch" "Fix its ### \`<file>\` headings, then run this call again"
    return 1
  fi
  while IFS= read -r lr_name; do
    case "$lr_name" in
    ""|/*|.|..|../*|*/../*|*/..|*/.|*'/./'*|./*|*'`'*|*'|'*|*'\'*|*.md.md) lr_bad=1 ;;
    *.md) lr_bad=0 ;;
    *) lr_bad=1 ;;
    esac
    if [ "$lr_bad" -ne 0 ] || has_cntrl "$lr_name"; then
      rm -f "$lr_names"
      da_refuse "routed canonical document has an unsafe path: $lr_name" "Fix that entry in .agent/docs/architecture.md, then run this call again"
    return 1
    fi
    if [ ! -e "$1/.agent/docs/$lr_name" ] && [ ! -L "$1/.agent/docs/$lr_name" ]; then
      rm -f "$lr_names"
      da_refuse "routed canonical document is missing: .agent/docs/$lr_name" "Restore the doc or remove its entry in .agent/docs/architecture.md, then run this call again"
    return 1
    fi
    lookup_add ".agent/docs/$lr_name" "$1/.agent/docs/$lr_name" || { rm -f "$lr_names"; return 1; }
  done <"$lr_names"
  rm -f "$lr_names"
}

run_lookup() {
  rl_root="$1"
  rl_query="$2"
  rl_limit="$3"
  rl_project="$4" # the checkout whose project sources to search, or empty
  local rl_sources="" rl_rc=0
  if has_cntrl "$rl_root"; then
    da_refuse "project root contains a control character and cannot be searched safely" "Pass a root path without control characters"
    return 1
  fi
  lookup_root_phys=$(cd "$rl_root" 2>/dev/null && pwd -P) || {
    da_refuse "cannot resolve project root: $rl_root" "Pass the folder that holds .agent/ as the last argument"
    return 1
  }
  if has_cntrl "$lookup_root_phys"; then
    da_refuse "physical project root contains a control character and cannot be searched safely" "Move the project to a path without control characters"
    return 1
  fi
  # A shared node (.agent linked to another checkout's node) lies outside the
  # root by design; runtime.sh decides which links count as one.
  lookup_node_phys=""
  if [ -L "$rl_root/.agent" ]; then
    lookup_node_phys=$(da_node_dir "$rl_root") || return 1
  fi
  lookup_list=$(mktemp "${TMPDIR:-/tmp}/memory-lookup-list.XXXXXX") || refuse "could not create or read a temporary file" "Check that the temporary folder is writable, then run this call again"
  lookup_hits=$(mktemp "${TMPDIR:-/tmp}/memory-lookup-hits.XXXXXX") || refuse "could not create or read a temporary file" "Check that the temporary folder is writable, then run this call again"
  : >"$lookup_list"
  # Project sources come first, so they lead a node file that matches as well.
  if [ -n "$rl_project" ]; then
    rl_project=$(da_root "$rl_project") || return 1
    rl_node=$(da_node_dir "$rl_root") || return 1
    rl_sources=$(da_project_sources "$rl_project" "$rl_node")
    rl_rc=$?
    case "$rl_rc" in 0) ;; 3) rl_rc=1 ;; *) return 1 ;; esac
    if [ -n "$rl_sources" ]; then
      while IFS=$'\t' read -r rl_file _; do
        printf '%s\t%s\n' "$rl_file" "$rl_project/$rl_file"
      done <<<"$rl_sources" >>"$lookup_list" || return 1
    fi
  fi
  lookup_add ".agent/purpose.md" "$rl_root/.agent/purpose.md" || return 1
  for rl_f in "$rl_root"/.agent/rules/*.md; do
    [ -e "$rl_f" ] || continue
    if [ "${rl_f##*/}" = learned.md ] && [ -d "$rl_root/.agent/rules/learned" ] && [ ! -L "$rl_root/.agent/rules/learned" ]; then
      continue
    fi
    lookup_add ".agent/rules/${rl_f##*/}" "$rl_f" || return 1
  done
  if [ -d "$rl_root/.agent/rules/learned" ] && [ ! -L "$rl_root/.agent/rules/learned" ]; then
    for rl_f in "$rl_root"/.agent/rules/learned/*.md; do
      [ -e "$rl_f" ] || continue
      lookup_add ".agent/rules/learned/${rl_f##*/}" "$rl_f" || return 1
    done
  fi
  lookup_add ".agent/memory.md" "$rl_root/.agent/memory.md" || return 1
  if [ -d "$rl_root/.agent/memory" ] && [ ! -L "$rl_root/.agent/memory" ]; then
    for rl_f in "$rl_root"/.agent/memory/*.md; do
      [ -e "$rl_f" ] || continue
      lookup_add ".agent/memory/${rl_f##*/}" "$rl_f" || return 1
    done
  fi
  lookup_routed_docs "$rl_root" || return 1

  # A single awk process scans literal file arguments and owns the boundaries.
  # A file ranks by how many distinct query words it holds, then by how many
  # its best line holds, so a long file that mentions each word somewhere
  # follows a fact that states them together.
  # It reads the paths from the list, so their number has no argument limit.
  # Each path is absolute, so awk never takes one for an assignment.
  if [ -s "$lookup_list" ]; then
  # A project search also gives a fact or guide its own index entry, so the two
  # take one result between them.
  LOOKUP_LIST="$lookup_list" awk -v query="$rl_query" -v project="${rl_project:+1}" "$terms_awk"'
    function clean(s) { gsub(/[\t\r\n]+/, " ", s); gsub(/[[:space:]]+/, " ", s); return substr(s,1,240) }
    FNR==1 {
      if (seen) emit(); seen=1; file=label[FILENAME]; owner=""
      exact=score=peak=0; excerpt=exact_excerpt=""
      for (k in got) delete got[k]
      isfact=(file ~ /^\.agent\/memory\//)
      front=(isfact && $0=="---")
      if (isfact) {
        name=file; sub(/.*\//,"",name); sub(/\.md$/,"",name); gsub(/-/," ",name)
        for (k in lt) delete lt[k]
        terms(name,lt); for (k in qt) if (k in lt) { got[k]=1; score++ }
      }
      if (front) next
    }
    # Frontmatter left open ends at the first line that is not a field.
    front { if ($0=="---") { front=0; next } if ($0 ~ /^[[:alpha:]_-]+:/) next; front=0 }
    file==".agent/memory.md" && /^<!--/ { next }
    project && file==".agent/memory.md" {
      owner=""
      if (match($0,/\]\(memory\/[^()]+\.md\)/)) owner=".agent/" substr($0,RSTART+2,RLENGTH-3)
    }
    project && file==".agent/docs/architecture.md" && /^#/ {
      owner=""
      if (match($0,/^### `[^`]+`[[:space:]]*$/)) { owner=$0; gsub(/^### `|`[[:space:]]*$/,"",owner); owner=".agent/docs/" owner }
    }
    owner!="" && (owner in present) { entry[owner]=entry[owner] $0 "\n"; next }
    { take($0) }
    function take(s,  k,here) {
      if(index(tolower(s),tolower(query))) { exact=1; if(exact_excerpt=="") exact_excerpt=clean(s) }
      for (k in lt) delete lt[k]
      terms(s,lt)
      for(k in qt) if(k in lt) { here++; if(!(k in got)) { got[k]=1; score++ } }
      if(here>peak || (excerpt=="" && s !~ /^[[:space:]]*$/)) { if(here>peak) peak=here; excerpt=clean(s) }
    }
    function emit(  kind,lines,n,i) {
      n=split(entry[file],lines,"\n")
      for (i=1; i<n; i++) take(lines[i])
      kind=exact ? "exact" : (score ? "overlap" : "")
      if(kind!="") printf "%s\t%d\t%d\t%d\t%s\t%s\n", kind, score, peak, ++order, file, (exact ? exact_excerpt : excerpt)
    }
    BEGIN {
      terms(query,qt)
      while ((getline path < ENVIRON["LOOKUP_LIST"]) > 0) {
        name=substr(path,1,index(path,"\t")-1)
        path=substr(path,length(name)+2)
        label[path]=name; present[name]=1; ARGV[ARGC++]=path
      }
    }
    END { if(seen) emit() }
  ' >"$lookup_hits.raw" && sort -t "$(printf '\t')" -k1,1 -k2,2nr -k3,3nr -k4,4n "$lookup_hits.raw" | cut -f1,5,6 >"$lookup_hits" || {
    da_refuse "canonical lookup could not read all selected files" "Check that the files under .agent/ are readable, then run this call again"
    return 1
  }
  else
    : >"$lookup_hits"
  fi

  rl_n=0
  rl_total=$(wc -l <"$lookup_hits" | tr -d '[:space:]') || return 1
  local versions version i
  local -a paths=() hits=() excerpts=() kinds=()
  for rl_kind in exact overlap; do
    while IFS=$'\t' read -r rl_hit_kind rl_file rl_excerpt; do
      [ "$rl_hit_kind" = "$rl_kind" ] || continue
      case "$rl_file" in .agent/*) paths+=("$rl_root/$rl_file") ;; *) paths+=("$rl_project/$rl_file") ;; esac
      hits+=("$rl_file")
      excerpts+=("$rl_excerpt")
      kinds+=("$rl_kind")
      rl_n=$((rl_n+1))
      [ "$rl_n" -lt "$rl_limit" ] || break 2
    done <"$lookup_hits"
  done
  if [ "$rl_n" -gt 0 ]; then
    versions=$(da_hash_files "${paths[@]}") || return 1
    i=0
    while IFS= read -r version; do
      [ -n "$version" ] && [ "$i" -lt "$rl_n" ] || return 1
      printf '%s\t%s\t%s\t%s\n' "${kinds[$i]}" "${hits[$i]}" "$version" "${excerpts[$i]}"
      i=$((i+1))
    done <<<"$versions"
    [ "$i" -eq "$rl_n" ] || return 1
  fi
  if [ "$rl_total" -gt "$rl_n" ]; then
    if [ "$rl_n" -ge 100 ]; then
      echo "memory.sh: lookup showed $rl_n of $rl_total matches; refine --query to see omitted matches (--limit maximum is 100)" >&2
    else
      rl_follow=$rl_total
      [ "$rl_follow" -le 100 ] || rl_follow=100
      echo "memory.sh: lookup showed $rl_n of $rl_total matches; rerun with --limit $rl_follow to show more (maximum 100)" >&2
    fi
  fi
  if [ "$rl_rc" -ne 0 ]; then
    echo "memory.sh: lookup could not search every project source, so a missing answer here proves nothing. Fix the links named above, then run this call again" >&2
  fi
  return "$rl_rc"
}

# Names up to three facts that share the most words with the one just written,
# for the caller to judge. It never refuses: wording cannot tell a correction
# from a neighbor. A fact is near when it shares at least NEAR_MIN_SHARED words
# and half the words of the shorter of the two. Both are chosen defaults.
NEAR_MIN_SHARED=3
near_facts() { # $1 memory directory, $2 the new fact file
  local nf_file nf_text nf_args=()
  for nf_file in "$1"/*.md; do
    [ "$nf_file" = "$2" ] || [ ! -f "$nf_file" ] || nf_args+=("$nf_file")
  done
  [ "${#nf_args[@]}" -gt 0 ] || return 0
  awk -v min="$NEAR_MIN_SHARED" "$terms_awk"'
    FNR==1 {
      if (files++ > 1) emit()
      file=FILENAME; front=($0=="---"); text=""
      for (k in own) delete own[k]
      if (front) next
    }
    front { if ($0=="---") { front=0; next } if ($0 ~ /^[[:alpha:]_-]+:/) next; front=0 }
    {
      if (text=="" && $0 !~ /^[[:space:]]*$/) { text=$0; gsub(/[[:space:]]+/," ",text); text=substr(text,1,160) }
      if (files==1) terms($0,mine); else terms($0,own)
    }
    function emit(  k,shared,a,b) {
      for (k in mine) { a++; if (k in own) shared++ }
      for (k in own) b++
      if (shared>=min && shared*2>=(a<b ? a : b)) printf "%d\t%s\t%s\n", shared, file, text
    }
    END { if (files>1) emit() }
  ' "$2" "${nf_args[@]}" | sort -t "$(printf '\t')" -k1,1nr -k2,2 | head -n 3 | cut -f2- \
    | while IFS=$'\t' read -r nf_file nf_text; do
      nf_file=${nf_file##*/}
      printf 'NEAR: memory/%s says: %s\n' "$nf_file" "$nf_text"
      printf 'NEAR: if that is the same fact, put the current text in it with memory.sh supersede --slug %s, then delete the new file and its index line\n' "${nf_file%.md}"
    done
}

validate_slug() {
  case "$1" in
  -*)
    refuse "--slug must not start with - (got '$1'), because the filename would read as a flag" "Pick another slug" ;;
  esac
  case "$1" in
  *[!abcdefghijklmnopqrstuvwxyz0123456789-]* | "")
    refuse "--slug must match [a-z0-9-]+ (got '$1')" "Pick a slug of lowercase letters, digits, and hyphens" ;;
  esac
}

# The names, values, paths, and ids of the old fact that no other file in the
# node would hold after a supersede, one per line as <class>\t<value>. Class
# id is a path, URL, host, ticket, constant, date, flag, or code name, which a
# rewrite loses only by mistake. Class value is a number or counted thing,
# which an update replaces. A value the new text or another node file still
# holds, matched without case, is kept. Each --drop value names one dropped on
# purpose. The session log, scripts, generated indexes, and the replaced texts
# supersede itself archived are not knowledge.
lost_anchors() { # $1 old fact file, $2 new body file, $3 node dir, $4 file listing --drop values
  local list
  list=$(mktemp "${TMPDIR:-/tmp}/memory-corpus.XXXXXX") || return 2
  (cd "$3" && find . \( -path ./scripts -o -path ./indexes -o -path ./.state -o -path ./archive/replaced \) -prune -o \
    -type f -name '*.md' ! -path "./memory/${1##*/}" ! -path ./session-log.md -print) >"$list" || { rm -f "$list"; return 2; }
  MS_OLD="$1" MS_BODY="$2" MS_LIST="$list" MS_NODE="$3" MS_DROP="$4" awk '
    function add(a, c) { if (a == "" || (a in seen)) return; seen[a] = 1; an[++n] = a; ac[n] = c }
    function scan(line,   s, m, w, i, t, lt, nx) {
      s = line
      while (match(s, /`[^`]+`/)) { add(substr(s, RSTART + 1, RLENGTH - 2), "id"); s = substr(s, RSTART + RLENGTH) }
      gsub(/`/, " ", line)
      m = split(line, w, /[ \t]+/)
      for (i = 1; i <= m; i++) {
        t = w[i]
        sub(/^[(\["'"'"'<]+/, "", t)
        sub(/[)\]"'"'"'>.,;:!?]+$/, "", t)
        sub(/('"'"'|\342\200\231)s$/, "", t)
        if (length(t) < 2) continue
        lt = tolower(t)
        if (t ~ /:\/\// || (t ~ /\// && (t ~ /\/$/ || t ~ /\.[A-Za-z0-9]+$/ || t ~ /^[.~]/))) add(t, "id")
        else if (t ~ /^[A-Z][A-Z0-9]*-[0-9]+$/ || t ~ /^[A-Z][A-Z0-9]*_[A-Z0-9_]+$/) add(t, "id")
        else if (t ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ || t ~ /^--[A-Za-z][A-Za-z0-9-]*$/) add(t, "id")
        else if (t ~ /^[a-z][a-z0-9]*[A-Z][A-Za-z0-9]*$/ || t ~ /^[A-Z][a-z0-9]+[A-Z][A-Za-z0-9]*$/) add(t, "id")
        else if (t ~ /[A-Za-z][A-Za-z0-9_-]*\.[A-Za-z][A-Za-z0-9_.:-]*/ && lt !~ /^(e\.g|i\.e|etc|vs)$/) add(t, "id")
        else if (t ~ /[0-9]/) add(t, "value")
        else if (lt ~ /^(two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|twice)$/ && i < m) {
          nx = tolower(w[i + 1]); sub(/[^a-z].*$/, "", nx)
          if (nx != "") add(lt " " nx, "value")
        }
      }
    }
    # A number is held when it appears with the same unit, spaced or not,
    # and with no digit on either side: 200ms is not held by HTTP 200.
    function has_num(text, num, unit,   p, q, at, end, rest) {
      p = 0
      while ((q = index(substr(text, p + 1), num)) > 0) {
        at = p + q
        end = at + length(num)
        p = at
        if (at > 1 && substr(text, at - 1, 1) ~ /[0-9.]/) continue
        if (substr(text, end, 1) ~ /[0-9]/) continue
        if (unit == "") return 1
        rest = substr(text, end)
        sub(/^ /, "", rest)
        if (index(rest, unit) == 1 && substr(rest, length(unit) + 1, 1) !~ /[a-z]/) return 1
      }
      return 0
    }
    function has_value(text, v,   num, unit) {
      if (!match(v, /[0-9][0-9.,]*/)) return index(text, v) > 0
      num = substr(v, RSTART, RLENGTH)
      sub(/[.,]+$/, "", num)
      unit = substr(v, RSTART + length(num))
      sub(/^[ .,]+/, "", unit)
      sub(/[^a-z%].*$/, "", unit)
      return has_num(text, num, unit)
    }
    function has_id(text, id,   pos, start, rest, prev, prefix) {
      start = 1
      while ((pos = index(substr(text, start), id)) > 0) {
        pos += start - 1
        prev = pos > 1 ? substr(text, pos - 1, 1) : ""
        rest = substr(text, pos + length(id))
        start = pos + 1
        if (prev ~ /[a-z0-9_-]/ || rest ~ /^([a-z0-9_-]|[.][a-z0-9_])/) continue
        if (index(id, ".") || index(id, "/")) {
          prefix = substr(text, 1, pos - 1)
          if (prefix ~ /[a-z0-9_-][.]$/) continue
          if (prev == "/" && prefix !~ /(^|[^a-z0-9_.\/-])[.]\/$/ && prefix !~ /:\/\/$/) continue
          if (rest ~ /^\// && prefix !~ /:\/\/$/) continue
        }
        return 1
      }
      return 0
    }
    BEGIN {
      f = ENVIRON["MS_OLD"]; k = 0; fm = 0
      while ((rc = getline line < f) > 0) {
        if (++k == 1 && line == "---") { fm = 1; continue }
        if (fm) { if (line == "---") fm = 0; continue }
        scan(line)
      }
      if (rc < 0) exit 2
      close(f)
      df = ENVIRON["MS_DROP"]
      while ((getline line < df) > 0) drop[tolower(line)] = 1
      close(df)
      for (i = 1; i <= n; i++) {
        key = tolower(an[i])
        if (!(key in drop)) { pending[i] = key; remaining++ }
      }
      lf = ENVIRON["MS_LIST"]
      p = ENVIRON["MS_BODY"]
      while (remaining) {
        while ((rc = getline line < p) > 0) {
          line = tolower(line)
          for (i in pending) {
            key = pending[i]
            if (ac[i] == "value" ? has_value(line, key) : has_id(line, key)) { delete pending[i]; remaining-- }
          }
          if (!remaining) break
        }
        if (rc < 0) exit 2
        close(p)
        if ((rc = getline rel < lf) <= 0) break
        p = ENVIRON["MS_NODE"] "/" rel
      }
      if (rc < 0) exit 2
      for (i = 1; i <= n; i++) if (i in pending) print ac[i] "\t" an[i]
    }
  '
  local rc=$?
  rm -f "$list"
  return "$rc"
}

# Writers in one checkout serialize on one lock per node, so parallel workers
# can write memory directly. absorb.sh takes the same lock.
memory_lock() {
  local state
  state=$(da_state_dir "$1") || exit 1
  memory_lock_path="$state/memory.lock"
  da_lock_wait "$memory_lock_path" || exit 1
  trap 'da_unlock "$memory_lock_path"; cleanup' EXIT
}

cmd="${1:-}"
[ $# -ge 1 ] && shift

case "$cmd" in
-h|--help)
  usage
  exit 0 ;;
lookup)
  query=""
  limit=20
  project=0
  root="."
  while [ $# -gt 0 ]; do
    case "$1" in
    --query) need_value "$@"; query="$2"; shift 2 ;;
    --limit) need_value "$@"; limit="$2"; shift 2 ;;
    --project) project=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --*) refuse_usage "unknown flag: $1" "Pass only the flags listed above" ;;
    *) root="$1"; shift ;;
    esac
  done
  [ -n "$query" ] || refuse "lookup requires --query <text>" "Run this call again with --query and the words to search for"
  case "$limit" in *[!0-9]*|"") refuse "--limit must be an integer from 1 to 100" "Pass such a number, or drop --limit for 20" ;; esac
  [ "$limit" -ge 1 ] && [ "$limit" -le 100 ] || refuse "--limit must be an integer from 1 to 100" "Pass such a number, or drop --limit for 20"
  # A linked worktree borrows the node but searches its own project files.
  checkout=""
  [ "$project" = 0 ] || checkout="$root"
  root=$(da_record_root "$root") || exit 1
  [ -d "$root/.agent" ] || refuse "$root/.agent does not exist" "Pass the folder that holds .agent/ as the last argument"
  run_lookup "$root" "$query" "$limit" "$checkout" || exit 1
  exit 0 ;;
new)
  slug=""
  title=""
  hook=""
  fact=""
  file=""
  scope="project"
  type="fact"
  root="."
  while [ $# -gt 0 ]; do
    case "$1" in
    --slug)
      need_value "$@"
      slug="$2"; shift 2 ;;
    --title)
      need_value "$@"
      title="$2"; shift 2 ;;
    --hook)
      need_value "$@"
      hook="$2"; shift 2 ;;
    --fact)
      need_value "$@"
      fact="$2"; shift 2 ;;
    --file)
      need_value "$@"
      file="$2"; shift 2 ;;
    --scope)
      need_value "$@"
      scope="$2"; shift 2 ;;
    --type)
      need_value "$@"
      type="$2"; shift 2 ;;
    -h | --help)
      usage; exit 0 ;;
    --*)
      refuse_usage "unknown flag: $1" "Pass only the flags listed above" ;;
    *)
      root="$1"; shift ;;
    esac
  done

  if [ -z "$slug" ] || [ -z "$title" ] || [ -z "$hook" ] || { [ -z "$fact" ] && [ -z "$file" ]; }; then
    refuse_usage "--slug, --title, --hook, and one of --fact or --file are required" "Run this call again with all of them"
  fi
  if [ -n "$fact" ] && [ -n "$file" ]; then
    refuse "--fact and --file were both given" "Pass one of them"
  fi
  [ -z "$file" ] || read_body "$file"

  validate_slug "$slug"

  case "$title" in
  *\[* | *\]*)
    refuse "--title must not contain [ or ], because it becomes the index link text" "Reword the title" ;;
  esac
  nl='
'
  case "$title$hook" in
  *"$nl"*)
    refuse "--title and --hook must be single-line" "Remove the line breaks" ;;
  esac

  case "$scope" in
  project | package | root) ;;
  *)
    refuse "--scope must be project, package, or root (got '$scope')" "Pass one of those, or drop --scope" ;;
  esac

  case "$type" in
  fact | reference) ;;
  *)
    refuse "--type must be fact or reference (got '$type')" "Pass one of those, or drop --type" ;;
  esac

  root=$(da_record_root "$root") || exit 1
  agent="$root/.agent"
  memory="$agent/memory.md"
  memdir="$agent/memory"
  factfile="$memdir/$slug.md"

  if [ ! -f "$memory" ] && ! da_make_private "$agent" memory.md; then
    refuse "$memory does not exist, and memory.sh writes only to an initialized node" "Pass the folder that holds .agent/ as the last argument"
  fi
  if [ ! -w "$memory" ]; then
    refuse "$memory is not writable, so the fact could not be indexed" "Make it writable, then run this call again"
  fi
  memory_lock "$root"
  if [ -e "$factfile" ]; then
    refuse "$factfile already exists" "Run memory.sh supersede --slug $slug --fact \"…\" to rewrite it, or pick a new slug"
  fi
  if grep -qE "^- \[[^]]*\]\(memory/$slug\.md\)" "$memory" 2>/dev/null; then
    refuse "$memory already indexes memory/$slug.md, which does not exist" "Remove that index line, or pick a new slug, then run this call again"
  fi

  mkdir -p "$memdir"
  date_stamp=$(date +%Y-%m-%d)


  facttmp="$factfile.tmp.$$"
  if {
    cat <<EOF
---
date: $date_stamp
scope: $scope
type: $type
---

EOF
    if [ -n "$file" ]; then cat "$body_tmp"; else printf '%s\n' "$fact"; fi
  } >"$facttmp"
  then :
  else
    rm -f "$facttmp"
    refuse "could not stage $factfile, so nothing was written" "Check that .agent/memory/ is writable, then run this call again"
  fi

  memorytmp="$memory.tmp.$$"
  if cat "$memory" >"$memorytmp" && printf -- '- [%s](memory/%s.md) — %s\n' "$title" "$slug" "$hook" >>"$memorytmp" \
    && mv "$facttmp" "$factfile" && mv "$memorytmp" "$memory"; then
    echo "memory.sh: wrote $factfile and indexed it in $memory"
    echo "memory.sh: search purpose, rules, routed docs, source, and existing facts first."
    echo "memory.sh: if one already states this, remove the new fact and update that source or its routing."
    echo "memory.sh: one fact per file — supersede in place with memory.sh supersede --slug <slug> --fact \"…\" (the body is rewritten, the date restamped, the filename kept), and drop it once no work here changes on it. Full contract: memory.md's header."
    near_facts "$memdir" "$factfile"
    printf 'written\t%s\t%s\n' "$slug" "$(digest_file "$factfile")"
    exit 0
  fi

  rm -f "$factfile"
  rm -f "$facttmp" "$memorytmp"
  refuse "could not publish the fact and its index line, so $factfile was removed" "Check that .agent/memory.md is writable, then run this call again"
  ;;

supersede)
  slug=""
  fact=""
  file=""
  expected=""
  drops=""
  scope=""
  type=""
  root="."
  while [ $# -gt 0 ]; do
    case "$1" in
    --slug)
      need_value "$@"
      slug="$2"; shift 2 ;;
    --fact)
      need_value "$@"
      fact="$2"; shift 2 ;;
    --file)
      need_value "$@"
      file="$2"; shift 2 ;;
    --expected)
      need_value "$@"
      expected="$2"; shift 2 ;;
    --drop)
      need_value "$@"
      drops="$drops$2"$'\n'; shift 2 ;;
    --scope)
      need_value "$@"
      scope="$2"; shift 2 ;;
    --type)
      need_value "$@"
      type="$2"; shift 2 ;;
    -h | --help)
      usage; exit 0 ;;
    --*)
      refuse_usage "unknown flag: $1" "Pass only the flags listed above" ;;
    *)
      root="$1"; shift ;;
    esac
  done

  if [ -z "$slug" ] || { [ -z "$fact" ] && [ -z "$file" ]; }; then
    refuse_usage "supersede needs --slug and one of --fact or --file" "Run this call again with both"
  fi
  if [ -n "$fact" ] && [ -n "$file" ]; then
    refuse "--fact and --file were both given" "Pass one of them"
  fi
  [ -z "$file" ] || read_body "$file"
  validate_slug "$slug"

  if [ -n "$scope" ]; then
    case "$scope" in
    project | package | root) ;;
    *)
      refuse "--scope must be project, package, or root (got '$scope')" "Pass one of those, or drop --scope" ;;
    esac
  fi
  if [ -n "$type" ]; then
    case "$type" in
    fact | reference) ;;
    *)
      refuse "--type must be fact or reference (got '$type')" "Pass one of those, or drop --type" ;;
    esac
  fi

  root=$(da_record_root "$root") || exit 1
  agent="$root/.agent"
  memory="$agent/memory.md"
  memdir="$agent/memory"
  factfile="$memdir/$slug.md"

  if [ ! -f "$memory" ] && ! da_make_private "$agent" memory.md; then
    refuse "$memory does not exist, and memory.sh writes only to an initialized node" "Pass the folder that holds .agent/ as the last argument"
  fi
  memory_lock "$root"
  if [ ! -f "$factfile" ]; then
    refuse "$factfile does not exist, so there is nothing to supersede" "Use memory.sh new to write a new fact"
  fi
  if ! grep -qE "^- \[[^]]*\]\(memory/$slug\.md\)" "$memory" 2>/dev/null; then
    refuse "$memory does not index memory/$slug.md" "Add its index line, then run this call again"
  fi
  actual=$(digest_file "$factfile") || refuse "could not read $factfile" "Check that it is readable, then run this call again"
  if [ -n "$expected" ] && [ "$expected" != "$actual" ]; then
    refuse "stale --expected for $slug, whose current version is $actual" "Read the fact again, then run this call with --expected $actual" 3
  fi

  fm_get() {
    awk -v k="$1" '
      NR == 1 && $0 != "---" { exit }
      NR == 1 { next }
      $0 == "---" { exit }
      index($0, k ": ") == 1 { print substr($0, length(k) + 3); exit }
    ' "$factfile"
  }
  [ -n "$scope" ] || scope=$(fm_get scope)
  [ -n "$type" ] || type=$(fm_get type)
  [ -n "$scope" ] || scope="project"
  [ -n "$type" ] || type="fact"

  # A rewrite changes the fact, never what the node knows: a name, path, or id
  # the old text held must stay in the new text or another node file.
  if [ -z "$file" ]; then
    body_tmp=$(mktemp "${TMPDIR:-/tmp}/memory-body.XXXXXX") || refuse "could not create a temporary body file" "Check that the temporary folder is writable, then run this call again"
    printf '%s\n' "$fact" >"$body_tmp" || refuse "could not write a temporary body file" "Check that the temporary folder is writable, then run this call again"
  fi
  drop_list="$body_tmp.drop"
  printf '%s' "$drops" >"$drop_list" || refuse "could not write a temporary file" "Check that the temporary folder is writable, then run this call again"
  lost=$(lost_anchors "$factfile" "$body_tmp" "$agent" "$drop_list") || { rm -f "$drop_list"; refuse "could not compare the old fact with the node" "Check that .agent/ is readable, then run this call again"; }
  rm -f "$drop_list"
  lost_ids=$(printf '%s\n' "$lost" | sed -n 's/^id	//p' | awk 'NR > 1 { printf ", " } { printf "%s", $0 }')
  lost_values=$(printf '%s\n' "$lost" | sed -n 's/^value	//p' | awk 'NR > 1 { printf ", " } { printf "%s", $0 }')
  if [ -n "$lost_ids" ]; then
    refuse "superseding $slug would drop $lost_ids, which no other file in the node holds, so $factfile is unchanged" "Keep each one that still holds in the new text, or first write it into the routed doc for this area (docs.sh new makes one). History, how-to, and stable knowledge never go into a new fact. For one that is no longer true, pass --drop <value>; checkpoint lists it for your report. Then run this call again"
  fi

  date_stamp=$(date +%Y-%m-%d)

  tmpfile="$factfile.tmp.$$"
  if {
    cat <<EOF
---
date: $date_stamp
scope: $scope
type: $type
---

EOF
    if [ -n "$file" ]; then cat "$body_tmp"; else printf '%s\n' "$fact"; fi
  } >"$tmpfile"
  then :
  else
    rm -f "$tmpfile"
    refuse "could not write $tmpfile, and $factfile is unchanged" "Check that .agent/memory/ is writable, then run this call again"
  fi
  kept=$(da_keep_replaced "$agent" memory "$factfile") || {
    rm -f "$tmpfile"
    refuse "could not keep the old text of $slug in the archive, and $factfile is unchanged" "Check that .agent/archive/ is writable, then run this call again"
  }
  if [ -n "$expected" ]; then
    actual=$(digest_file "$factfile") || { rm -f "$tmpfile"; refuse "could not read $factfile" "Check that it is readable, then run this call again"; }
    if [ "$expected" != "$actual" ]; then
      rm -f "$tmpfile"
      refuse "stale --expected for $slug immediately before publication, whose current version is $actual" "Read the fact again, then run this call with --expected $actual" 3
    fi
  fi
  if mv "$tmpfile" "$factfile"
  then
    echo "memory.sh: superseded $factfile and stamped $date_stamp"
    echo "memory.sh: kept the old text at $kept. Delete that copy if the old text held a secret."
    [ -z "$lost_values" ] || echo "memory.sh: no file in the node holds these values from the old text any more: $lost_values. Put back each one that still holds, and name each one that was false in your report."
    # The next checkpoint lists what left the node, so the report names it.
    gone=$(printf '%s' "$drops" | awk 'NF { printf "%s%s", (n++ ? ", " : ""), $0 }')
    [ -z "$lost_values" ] || gone="${gone:+$gone, }$lost_values"
    if [ -n "$gone" ]; then
      printf 'memory/%s.md\t%s\n' "$slug" "$gone" >>"$(da_state_dir "$root")/dropped" \
        || echo "memory.sh: could not record the dropped values for checkpoint; name them in your report: $gone"
    fi
    echo "memory.sh: the index line in $memory is unchanged — edit its title or hook by hand if the fact's hook moved."
    echo "memory.sh: drop the fact once no work here changes on it. Full contract: memory.md's header."
    printf 'superseded\t%s\t%s\n' "$slug" "$(digest_file "$factfile")"
    exit 0
  fi

  rm -f "$tmpfile"
  refuse "could not replace $factfile, which is unchanged" "Check that .agent/memory/ is writable, then run this call again"
  ;;

"")
  refuse_usage "no command was given" "Pass one of the commands listed above"
  ;;

*)
  refuse_usage "unknown command: $cmd" "Pass one of the commands listed above"
  ;;
esac
