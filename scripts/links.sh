#!/usr/bin/env bash

set -u
unset CDPATH

case "${BASH_SOURCE[0]}" in */*) selfdir=${BASH_SOURCE[0]%/*} ;; *) selfdir=. ;; esac
[ -f "$selfdir/runtime.sh" ] || { echo 'links.sh: runtime.sh is missing. Update this node with node.sh update from the dot-agent repository' >&2; exit 1; }
# shellcheck source=runtime.sh
. "$selfdir/runtime.sh"

root="${1:-.}"
case "$root" in
-h | --help)
  cat <<'EOF'
Usage: links.sh [root]

Reports ORPHAN: (a file in the node nothing cites) and BROKEN: (a node path
cited by a node file that does not exist). Paths outside .agent/ are out of
scope for both. A doc under docs/ stamped <!-- Checked: <sha> --> by
docs.sh check also gets STALE: (a project path it cites changed in a commit
after the stamp). root defaults to . — findings never change the exit status.
A root holding no .agent/ is a usage error and exits 1.
EOF
  exit 0 ;;
esac

agent="$root/.agent"
if [ ! -d "$agent" ]; then
  echo "links.sh: no .agent directory at $agent — run from the node's project root, or pass that root as an argument" >&2
  exit 1
fi

# File lists reach awk through files in this folder. An argument list and an
# environment string both have a size limit, and a node with thousands of docs
# passes it, after which awk would not start.
lists=$(mktemp -d "${TMPDIR:-/tmp}/links.XXXXXX") \
  || da_refuse "could not create a temporary folder" "Check that the temporary folder is writable, then run this call again" || exit
trap 'rm -rf "$lists"' EXIT
list_to() { # $1 file, then the items, one per line
  local f=$1
  shift
  printf '%s\n' "$@" >"$f" \
    || da_refuse "could not write the temporary list $f" "Check that the temporary folder is writable, then run this call again" || exit
}

is_exempt() {
  case "$1" in
  purpose.md | memory.md | session-log.md) return 0 ;;
  rules/* | docs/architecture.md) return 0 ;;
  memory/* | archive/* | scripts/* | indexes/*) return 0 ;;
  skills/* | workflows/* | agents/* | others/* | tmp/*) return 0 ;;
  esac
  return 1
}

# -H follows a link given on the command line: a worktree may hold .agent as a
# link to the node of another checkout, and find would otherwise stop at it.
nodefiles=()
while IFS= read -r f; do
  [ -n "$f" ] && nodefiles+=("$f")
done < <(find -H "$agent" -type f -name '*.md' 2>/dev/null | LC_ALL=C sort)

# Other checkouts under the root, linked worktrees above all, hold files that
# are not this checkout's, and an orchestrator can keep dozens of them there.
# Git lists no file of another checkout, and the find walk prunes the
# worktrees git names.
git_lists_root() { # the root is in a work tree that does not ignore it
  local top prefix
  top=$(git -C "$root" rev-parse --show-toplevel 2>/dev/null) || return 1
  prefix=$(git -C "$root" rev-parse --show-prefix 2>/dev/null) || return 1
  [ -n "$prefix" ] || return 0
  git -C "$top" check-ignore -q --no-index -- "${prefix%/}" 2>/dev/null
  [ "$?" -eq 1 ]
}
git_markdown() { # the basenames git lists, tracked and untracked; fails when git cannot list them
  set -o pipefail
  {
    git -C "$root" ls-files -z --recurse-submodules -- '*.md' \
      && git -C "$root" ls-files -z --others --exclude-standard -- '*.md'
  } 2>/dev/null | while IFS= read -r -d '' f; do
    case "/$f" in
    */node_modules/* | */vendor/* | */.venv/* | */dist/* | */build/* | */target/*) continue ;;
    esac
    if [ -f "$root/$f" ] && [ ! -L "$root/$f" ]; then printf '%s\n' "${f##*/}"; fi
  done | LC_ALL=C sort -u
}
find_markdown() { # the basenames under the root
  local worktree_prune=() phys wt
  phys=$(cd "$root" 2>/dev/null && pwd -P) || phys=""
  if [ -n "$phys" ]; then
    while IFS= read -r wt; do
      case "$wt" in
      "$phys"/*) worktree_prune+=(-o -path "${root%/}/${wt#"$phys"/}") ;;
      esac
    done < <(git -C "$root" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
  fi
  find "$root" \( -name .git -o -name node_modules -o -name vendor \
    -o -name .venv -o -name dist -o -name build -o -name target \
    ${worktree_prune[@]+"${worktree_prune[@]}"} \) -prune -o \
    -type f -name '*.md' -print 2>/dev/null | sed 's|.*/||' | LC_ALL=C sort -u
}
{ git_lists_root && projbasenames=$(git_markdown); } || projbasenames=$(find_markdown)
projbasenames=$'\n'"$projbasenames"$'\n'

strip_comments() {
  awk '
    incm { if (/-->/) { incm = 0; sub(/.*-->/, "") } else next }
    { gsub(/<!--.*-->/, "") }
    /<!--/ { incm = 1; sub(/<!--.*/, "") }
    { print }
  ' "$1"
}

if [ "${#nodefiles[@]}" -eq 0 ]; then
  echo "links.sh: no markdown files to audit under $agent"
  exit 0
fi

corpus=()
for f in "${nodefiles[@]}"; do
  rel=${f#"$agent"/}
  case "$rel" in
  archive/* | skills/* | workflows/* | agents/* | others/* | tmp/*) continue ;;
  esac
  corpus+=("$f")
done
for ep in "$root/CLAUDE.md" "$root/AGENTS.md" "$root/.cursorrules" \
  "$root/.github/copilot-instructions.md" "$root/.claude/CLAUDE.md"; do
  [ -s "$ep" ] && corpus+=("$ep")
done

if [ "${#corpus[@]}" -eq 0 ]; then
  echo "links.sh: no markdown files to audit under $agent"
  exit 0
fi

findings=0
audited=0
audit=()
for f in "${nodefiles[@]}"; do
  rel=${f#"$agent"/}
  is_exempt "$rel" && continue
  audited=$((audited + 1))
  audit+=("$rel")
done

# One awk pass over the corpus answers every audited file. A line citing a
# file's path also holds its basename, so the basename alone decides. Every
# basename ends in .md, so each ".md" in a line is looked up at the lengths
# the basenames take.
uncited=$'\n'
if [ "$audited" -gt 0 ]; then
  uncited=$'\n'$(
    list_to "$lists/audit" "${audit[@]}"
    list_to "$lists/corpus" "${corpus[@]}"
    LINKS_AGENT=$agent LINKS_AUDIT="$lists/audit" LINKS_CORPUS="$lists/corpus" awk '
      BEGIN {
        n = 0
        while ((getline line < ENVIRON["LINKS_AUDIT"]) > 0) rel[++n] = line
        for (i = 1; i <= n; i++) {
          path[i] = ENVIRON["LINKS_AGENT"] "/" rel[i]
          base = rel[i]
          sub(/.*\//, "", base)
          want[base] = want[base] " " i
          size[length(base)] = 1
        }
        left = n
        while (left > 0 && (getline c < ENVIRON["LINKS_CORPUS"]) > 0) {
          while (left > 0 && (getline line < c) > 0) {
            p = 0
            while ((k = index(substr(line, p + 1), ".md")) > 0) {
              p += k
              for (l in size) {
                if (l + 0 > p + 2) continue
                s = substr(line, p + 3 - l, l + 0)
                if (!(s in want)) continue
                m = split(want[s], ids, " ")
                for (j = 1; j <= m; j++)
                  if (!cited[ids[j]] && path[ids[j]] != c) { cited[ids[j]] = 1; left-- }
              }
            }
          }
          close(c)
        }
        for (i = 1; i <= n; i++) if (!cited[i]) print rel[i]
        exit
      }
    '
  )$'\n'
fi
for rel in ${audit[@]+"${audit[@]}"}; do
  case "$uncited" in *$'\n'"$rel"$'\n'*) ;; *) continue ;; esac
  case "$rel" in
  */references/* | references/*)
    echo "ORPHAN: $rel — nothing cites it; a reference carries no routing entry, so an uncited one is unreachable: cite it from its area doc, or retire it to archive/" ;;
  *)
    echo "ORPHAN: $rel — nothing in the node cites it" ;;
  esac
  findings=$((findings + 1))
done

nodebases=$'\n'
for nf in "${nodefiles[@]}"; do nodebases="$nodebases${nf##*/}"$'\n'; done
sources=()
for c in "${corpus[@]}"; do
  case "${c#"$agent"/}" in
  session-log.md | archive/* | rules/*) continue ;;
  esac
  sources+=("$c")
done
# One awk pass reads every source. Per file it prints the name, then the link
# targets and backticked .md spans outside comments. An unreadable file comes
# back marked, and strip_comments reports it on stderr as before.
while IFS= read -r rec; do
  case "$rec" in
  U*)
    strip_comments "${rec#U}" >/dev/null
    strip_comments "${rec#U}" >/dev/null
    continue ;;
  F*)
    c=${rec#F}
    dir=${c%/*}
    reported=""
    continue ;;
  esac
  target=${rec#T}
  [ -n "$target" ] || continue
  case "$target" in
  http* | \#* | mailto:*) continue ;;
  *'<'* | *'>'* | *'…'* | *'*'*) continue ;;   # template placeholders
  esac
  case "$target" in *.md) ;; *) continue ;; esac

  stripped=${target#./}
  inagent=${stripped#.agent/}
  case "$inagent" in
  docs/* | memory/* | rules/* | archive/* | scripts/*) ;;
  */*) continue ;;
  *) ;;
  esac

  tbase=${inagent##*/}
  if [ -e "$dir/$stripped" ] || [ -e "$agent/$inagent" ] || [ -e "$root/$stripped" ]; then
    continue
  fi
  case "$nodebases" in *$'\n'"$tbase"$'\n'*) continue ;; esac
  case "$projbasenames" in *$'\n'"$tbase"$'\n'*) continue ;; esac
  case " $reported " in *" $target "*) continue ;; esac
  reported="$reported $target"
  echo "BROKEN: ${c#"$root"/} cites $target — no such file in the node"
  findings=$((findings + 1))
done < <(
  [ "${#sources[@]}" -eq 0 ] || { list_to "$lists/sources" "${sources[@]}" && LINKS_SOURCES="$lists/sources" awk '
    BEGIN {
      while ((getline c < ENVIRON["LINKS_SOURCES"]) > 0) {
        incm = 0
        links = 0
        spans = 0
        r = (getline < c)
        if (r < 0) { print "U" c; continue }
        print "F" c
        for (; r > 0; r = (getline < c)) {
          if (incm) { if (/-->/) { incm = 0; sub(/.*-->/, "") } else continue }
          gsub(/<!--.*-->/, "")
          if (/<!--/) { incm = 1; sub(/<!--.*/, "") }
          s = $0
          while (match(s, /[]][(][^)]+[)]/)) {
            link[++links] = substr(s, RSTART + 2, RLENGTH - 3)
            s = substr(s, RSTART + RLENGTH)
          }
          s = $0
          while (match(s, /`[^`]+\.md`/)) {
            span[++spans] = substr(s, RSTART + 1, RLENGTH - 2)
            s = substr(s, RSTART + RLENGTH)
          }
        }
        close(c)
        for (i = 1; i <= links; i++) print "T" link[i]
        for (i = 1; i <= spans; i++) print "T" span[i]
      }
      exit
    }
  '; }
)

if [ "$findings" -eq 0 ]; then
  echo "links.sh: $audited files audited, no orphans or broken links"
fi

# The drift check is opt-in per doc: only a doc docs.sh check has stamped is
# compared against git history, and a node with no stamp prints nothing here.
stamp_of() { # the doc's Checked stamp, from its opening lines
  head -n 5 "$1" | sed -n 's/^<!-- Checked: \(.*\) -->$/\1/p' | head -n 1
}
# Both functions below answer in REPLY, because they run once per cited word
# and a subshell for each made the audit take minutes on a large node.
phys_in="" phys_out=""
project_path() { # $1 a cited path, $2 the citing doc's directory: the project-relative path, or nothing
  local c=${1#./} base t dir p
  REPLY=""
  [ -n "$c" ] || return 0
  for base in "$root" "$2"; do
    t="$base/$c"
    [ -e "$t" ] || continue
    if [ -d "$t" ]; then
      # A bare word such as `src` is prose, not a cited directory.
      case "$c" in */*) ;; *) return 0 ;; esac
      dir=$t
    else
      dir=${t%/*}
    fi
    if [ "$dir" != "$phys_in" ]; then
      phys_out=$(cd "$dir" 2>/dev/null && pwd -P) || { phys_in=""; continue; }
      phys_in=$dir
    fi
    p=$phys_out
    [ -d "$t" ] || p="$p/${t##*/}"
    case "$p" in "$root_phys"/*) ;; *) continue ;; esac
    p=${p#"$root_phys"/}
    case "$p" in .agent | .agent/* | .git | .git/*) return 0 ;; esac
    [ -d "$t" ] && p="$p/"
    REPLY=$p
    return 0
  done
}

flat_path() { # $1 a relative path: the same path without ., .. and empty parts, or nothing when it leaves the root
  local rest="$1/" part out=""
  REPLY=""
  while [ -n "$rest" ]; do
    part=${rest%%/*}
    rest=${rest#*/}
    case "$part" in
    '' | .) ;;
    ..)
      [ -n "$out" ] || return 0
      case "$out" in */*) out=${out%/*} ;; *) out="" ;; esac ;;
    *) out="${out:+$out/}$part" ;;
    esac
  done
  REPLY=$out
}

docfiles=()
for f in "${nodefiles[@]}"; do
  case "${f#"$agent"/}" in
  docs/architecture.md) continue ;;
  docs/*) docfiles+=("$f") ;;
  esac
done
# One awk pass reads every doc's stamp the way stamp_of does. An unreadable
# doc comes back marked, and stamp_of reports it on stderr as before.
stamped=()
stamps=()
unstamped=0
i=0
while IFS= read -r rec; do
  f=${docfiles[$i]}
  i=$((i + 1))
  case "$rec" in
  U) stamp_of "$f" >/dev/null; unstamped=$((unstamped + 1)) ;;
  S) unstamped=$((unstamped + 1)) ;;
  *) stamped+=("$f"); stamps+=("${rec#S}") ;;
  esac
done < <(
  [ "${#docfiles[@]}" -eq 0 ] || { list_to "$lists/docfiles" "${docfiles[@]}" && LINKS_DOCFILES="$lists/docfiles" awk '
    BEGIN {
      while ((getline c < ENVIRON["LINKS_DOCFILES"]) > 0) {
        r = (getline < c)
        if (r < 0) { print "U"; continue }
        found = 0
        stamp = ""
        for (k = 1; r > 0 && k <= 5; k++) {
          if (!found && /^<!-- Checked: .* -->$/) { found = 1; stamp = substr($0, 15, length($0) - 18) }
          r = (getline < c)
        }
        close(c)
        print "S" stamp
      }
      exit
    }
  '; }
)

if [ "${#stamped[@]}" -gt 0 ]; then
  root_phys=$(cd "$root" && pwd -P)
  if ! command -v git >/dev/null 2>&1 \
    || ! git -C "$root" rev-parse --verify --quiet 'HEAD^{commit}' >/dev/null 2>&1; then
    echo "links.sh: ${#stamped[@]} docs carry a Checked stamp, but $root is not a git repository with commits — drift check skipped"
    exit 0
  fi
  tab=$'\t'
  prefix=$(git -C "$root" rev-parse --show-prefix)

  # A squash or rebase merge leaves the stamped commit behind. The commit that
  # brought the stamp into this history stands in for it, so later changes are
  # still seen. A shallow clone cannot tell which commit that was.
  bases=()
  shallow=""
  for i in "${!stamped[@]}"; do
    stamp=${stamps[$i]}
    bases[i]=""
    case "$stamp" in '' | *[!0123456789abcdef]*) continue ;; esac
    if [ "$i" -gt 0 ] && [ "$stamp" = "${stamps[$((i - 1))]}" ]; then bases[i]=${bases[$((i - 1))]}; continue; fi
    bases[i]=$(git -C "$root" rev-parse --verify --quiet "$stamp^{commit}" 2>/dev/null) || bases[i]=""
    if [ -n "${bases[$i]}" ] && git -C "$root" merge-base --is-ancestor "${bases[$i]}" HEAD 2>/dev/null; then continue; fi
    [ -n "$shallow" ] || shallow=$(git -C "$root" rev-parse --is-shallow-repository)
    [ "$shallow" = false ] || continue
    found=$(git -C "$root" -c log.showSignature=false log --reverse --no-renames --format=%H -S"<!-- Checked: $stamp -->" -- .agent/docs 2>/dev/null | head -n 1)
    bases[i]=${found:-${bases[$i]}}
  done

  # macOS can spell an accented file name in two ways. Git stores the composed
  # one there, so every name this pass compares is composed first.
  compose='cat'
  if [ "$(git -C "$root" config --get core.precomposeunicode 2>/dev/null)" = true ] \
    && printf x | iconv -f UTF-8-MAC -t UTF-8 >/dev/null 2>&1; then compose='iconv -c -f UTF-8-MAC -t UTF-8'; fi

  # One record per citation: doc number, order, kind, path. Kind P is a path
  # that exists. Kind G is a word that does not, kept when Git held it at the
  # stamp: it was removed or renamed since, the worst drift a doc can carry.
  order=0
  for i in "${!stamped[@]}"; do
    [ -n "${bases[$i]}" ] || continue
    d=${stamped[$i]}
    dir=${d%/*}
    docdir=${dir#"$root"/}
    docdir=${docdir#./}
    while IFS= read -r cand; do
      [ -n "$cand" ] || continue
      order=$((order + 1))
      project_path "$cand" "$dir"
      if [ -n "$REPLY" ]; then
        printf '%s\t%s\tP\t%s\n' "$i" "$order" "$REPLY"
        continue
      fi
      c=${cand#./}
      c=${c%/}
      case "$c" in '' | /* | *[[:space:]]*) continue ;; esac
      case "$cand" in */*) kind=G/ ;; *) kind=G ;; esac
      for try in "$c" "$docdir/$c"; do
        flat_path "$try"
        case "$REPLY" in '' | .agent | .agent/* | .git | .git/*) continue ;; esac
        [ -e "$root/$REPLY" ] || printf '%s\t%s\t%s\t%s\n' "$i" "$order" "$kind" "$REPLY"
      done
    done < <(da_doc_citations "$d")
  done | $compose >"$lists/cited"
  : >"$lists/types"
  while IFS=$tab read -r i order kind path; do
    case "$kind" in G*) printf '%s:./%s\n' "${bases[$i]}" "$path" ;; esac
  done <"$lists/cited" >"$lists/asked"
  [ ! -s "$lists/asked" ] || git -C "$root" cat-file --batch-check='%(objecttype)' <"$lists/asked" >"$lists/types" 2>/dev/null
  awk -F '\t' -v types="$lists/types" '
    {
      path = $4
      if ($3 != "P") {
        if ((getline type < types) <= 0) exit
        if (type !~ /^(blob|tree|commit)$/ || $2 == found) next
        found = $2
        if (type == "tree") { if ($3 == "G") next; path = path "/" }
      }
      if (!seen[$1, path]++) print $1 "\t" ($3 == "P" ? "P" : "G") "\t" path
    }
  ' "$lists/cited" >"$lists/paths"

  # Read history once. --full-history keeps Git from dropping a merged branch
  # whose result matches the other side, so every commit that changed a path
  # counts, and -c lists what a merge itself changed.
  : >"$lists/log"
  : >"$lists/after"
  if [ -s "$lists/paths" ]; then
    for base in "${bases[@]}"; do [ -z "$base" ] || printf '%s\n' "$base"; done | sort -u >"$lists/bases"
    # History below a commit that every base shares answers nothing.
    bottom=HEAD
    while IFS= read -r base; do
      bottom=$(git -C "$root" merge-base "$bottom" "$base" 2>/dev/null) || { bottom=""; break; }
    done <"$lists/bases"
    {
      printf 'HEAD\n'
      [ -z "$bottom" ] || printf '^%s\n' "$bottom"
      printf -- '--\n'
      cut -f3 "$lists/paths" | sort -u
      for i in "${!stamped[@]}"; do printf '.agent/%s\n' "${stamped[$i]#"$agent"/}"; done | $compose
    } >"$lists/query"
    git -C "$root" --literal-pathspecs -c diff.relative=false -c log.showSignature=false -c log.follow=false \
      log --stdin --full-history --no-renames --ignore-submodules=none -c --name-only -z --format='%x01%H' <"$lists/query" >"$lists/log.z" \
      || da_refuse "could not read the project's history, so no doc was checked for drift" "Fix what Git reports above, then run this call again" || exit
    tr '\0' '\n' <"$lists/log.z" >"$lists/log"
    while IFS= read -r base; do
      printf '\001%s\n' "$base"
      git -C "$root" rev-list "$base..HEAD"
    done <"$lists/bases" >"$lists/after"
  fi

  for i in "${!stamped[@]}"; do
    printf '%s\t%s\t%s\t%s\n' "$i" "${stamped[$i]#"$agent"/}" "${stamps[$i]}" "${bases[$i]}"
  done | $compose >"$lists/stamped"
  PREFIX=$prefix awk -F '\t' '
    BEGIN { prefix = ENVIRON["PREFIX"]; mark = sprintf("%c", 1) }
    FILENAME ~ /\/paths$/ { wanted[$3] = 1; cites[$1, ++count[$1]] = $3; gone[$1, $3] = ($2 == "G"); next }
    FILENAME ~ /\/after$/ {
      if (substr($0, 1, 1) == mark) base = substr($0, 2); else after[base, $0] = 1
      next
    }
    FILENAME ~ /\/log$/ {
      if ($0 == "") next
      if (substr($0, 1, 1) == mark) { commit = substr($0, 2); next }
      name = $0
      if (prefix != "") { if (index(name, prefix) != 1) next; name = substr(name, length(prefix) + 1) }
      changed[commit, name] = 1
      hit(name)
      hit(name "/")
      while (match(name, /\/[^\/]*$/)) { name = substr(name, 1, RSTART - 1); hit(name "/") }
      next
    }
    function hit(path) {
      if ((path in wanted) && last[path] != commit) { last[path] = commit; hits[path] = hits[path] " " commit }
    }
    {
      if ($4 == "") {
        print "links.sh: " $2 " is stamped at " $3 ", which is not a commit in this repository — re-read the code it cites, then restamp it with docs.sh check"
        next
      }
      for (j = 1; j <= count[$1]; j++) {
        path = cites[$1, j]
        n = 0
        m = split(hits[path], commits, " ")
        for (k = 1; k <= m; k++)
          # A commit that also changed the doc is not counted: the doc moved
          # with the code, which is what restamping in the same change records.
          if ((($4, commits[k]) in after) && !((commits[k], ".agent/" $2) in changed)) n++
        if (!n) continue
        print "STALE: " $2 " cites " path ", " (gone[$1, path] ? "removed or renamed" : "changed") " in " n (n == 1 ? " commit" : " commits") " since checked at " $3
      }
    }
  ' "$lists/paths" "$lists/after" "$lists/log" "$lists/stamped" >"$lists/report" \
    || da_refuse "could not compare the docs with Git history" "Check that the temporary folder is writable, then run this call again" || exit
  cat "$lists/report"
  stale=$(grep -c '^STALE: ' "$lists/report")
  if [ "$stale" -eq 0 ]; then
    echo "links.sh: drift check — ${#stamped[@]} stamped docs, $unstamped unstamped, no cited project path changed since its stamp"
  else
    echo "links.sh: drift check — ${#stamped[@]} stamped docs, $unstamped unstamped, $stale stale citations — re-read the cited code, update the doc, then restamp it with docs.sh check --name <doc>"
  fi
fi

exit 0
