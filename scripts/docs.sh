#!/usr/bin/env bash

set -u
export LC_ALL=C
unset CDPATH

case "${BASH_SOURCE[0]}" in */*) selfdir=${BASH_SOURCE[0]%/*} ;; *) selfdir=. ;; esac
[ -f "$selfdir/runtime.sh" ] || { echo 'docs.sh: runtime.sh is missing. Update this node with node.sh update from the dot-agent repository' >&2; exit 1; }
# shellcheck source=runtime.sh
. "$selfdir/runtime.sh"

usage() {
  cat <<'EOF'
Usage: docs.sh new --name <file> --read-when "…" [root]
       docs.sh rehook --name <file> --read-when "…" [root]
       docs.sh sync [--name <file> [--read-when "…"]] [root]
       docs.sh catalog --catalog <file> --name <symbol> --path <project-path> --when "…" [root]
       docs.sh check --name <file> [root]
       docs.sh route [root] --paths <path>... [--base <ref>]
       docs.sh route [root] --base <ref>
       docs.sh route [root] --query "topic terms" [--explain] [--paths <path>...]

root defaults to . — new writes <root>/.agent/docs/<file> and a routing row
in <root>/.agent/docs/architecture.md; rehook rewrites an existing doc's
"Read when:" header and its routing row to the new text, both or neither.
sync reconciles one doc's routing entry with its header and headings, or every
routed doc's when --name is left out.
check records HEAD in the doc's "Checked:" stamp, after you have re-read the
code the doc cites; links.sh reports cited paths changed since that commit.
--query finds topic and fact pointers, catalogs and other doc names.
--explain reports matching fields, scores and omissions on stderr.
With --paths or --base, route prints one line per routed doc that cites a given path, stamped or not:
  ROUTE: <doc path> | <Read when: hook> | <cited path>
A cited directory written with a slash matches every path under it. --paths takes the arguments up
to the next flag, so give root first. --base adds the paths changed since the
merge base of <ref> and HEAD, plus untracked files. route writes nothing and
exits 0 whatever it finds.
EOF
}

need_value() {
  case "${2-}" in
  --name|--read-when|--catalog|--path|--when)
    echo "docs.sh: $1 needs a value, got the flag $2" >&2
    usage >&2
    exit 1 ;;
  esac
  if [ $# -lt 2 ]; then
    echo "docs.sh: $1 needs a value" >&2
    usage >&2
    exit 1
  fi
}

validate_cell() {
  vc_flag="$1"
  vc_value="$2"
  vc_nl='
'
  vc_tab=$(printf '\t')
  case "$vc_value" in
  ""|*"$vc_nl"*|*"$vc_tab"*|*'|'*|*'\'*)
    echo "docs.sh: $vc_flag must be nonempty and contain no newline, tab, |, or backslash" >&2
    exit 1 ;;
  esac
  if printf '%s' "$vc_value" | grep -q '[[:cntrl:]]'; then
    echo "docs.sh: $vc_flag must contain no control characters" >&2
    exit 1
  fi
}

doc_filename() {
  df_nl='
'
  case "$1" in *.md) df_name="$1" ;; *) df_name="$1.md" ;; esac
  case "$df_name" in
  /*|.|..|../*|*/../*|*/..|*/.|*'/./'*|./*|*'`'*|*'|'*|*'\'*|*"$df_nl"*) return 1 ;;
  esac
  printf '%s' "$df_name" | grep -q '[[:cntrl:]]' && return 1
  printf '%s\n' "$df_name"
}

derive_sections() {
  awk '
    function run(s,ch, i) { for(i=1;i<=length(s) && substr(s,i,1)==ch;i++); return i-1 }
    {
      line=$0; sub(/^[[:space:]]*/,"",line)
      ch=substr(line,1,1); count=run(line,ch)
      if(!fence && (ch=="`" || ch=="~") && count>=3) { fence=ch; width=count; next }
      if(fence) {
        if(ch==fence && count>=width) { rest=substr(line,count+1); if(rest ~ /^[[:space:]]*$/) { fence=""; width=0 } }
        next
      }
    }
    /^## [^#]/ {
      h=substr($0,4); sub(/[[:space:]]+#+[[:space:]]*$/, "", h)
      if(out!="") out=out " · "; out=out h
    }
    END { print out }
  ' "$1"
}

write_arch_header() {
  cat <<'EOF'
# Architecture routing table
<!-- Entries route the canonical docs in this directory. -->
EOF
}

cmd="${1:-}"
[ $# -ge 1 ] && shift

case "$cmd" in
-h|--help)
  usage
  exit 0 ;;
new)
  name=""
  readwhen=""
  root="."
  while [ $# -gt 0 ]; do
    case "$1" in
    --name)
      need_value "$@"
      name="$2"; shift 2 ;;
    --read-when)
      need_value "$@"
      readwhen="$2"; shift 2 ;;
    -h | --help)
      usage; exit 0 ;;
    --*)
      echo "docs.sh: unknown flag: $1" >&2; usage >&2; exit 1 ;;
    *)
      root="$1"; shift ;;
    esac
  done

  if [ -z "$name" ] || [ -z "$readwhen" ]; then
    echo "docs.sh: --name and --read-when are both required" >&2
    usage >&2
    exit 1
  fi

  nl='
'
  case "$readwhen" in
  *"$nl"*)
    echo "docs.sh: --read-when must be single-line" >&2
    exit 1 ;;
  *"|"*)
    echo "docs.sh: --read-when must not contain | — it becomes a routing-table cell" >&2
    exit 1 ;;
  *"-->"*)
    echo "docs.sh: --read-when must not contain --> — it would close the \"Read when:\" header comment early" >&2
    exit 1 ;;
  esac

  case "$name" in
  *.md) base="${name%.md}" ;;
  *) base="$name" ;;
  esac
  filename="$base.md"

  case "$base" in
  */*/*)
    echo "docs.sh: --name may nest at most one folder deep (got '$name')" >&2
    exit 1 ;;
  */*)
    subdir="${base%%/*}"
    leaf="${base##*/}"
    if [ -z "$subdir" ]; then
      echo "docs.sh: --name parts must match [a-z0-9-]+ (got '$name')" >&2
      exit 1
    fi ;;
  *)
    subdir=""
    leaf="$base" ;;
  esac
  case "$subdir" in
  -*)
    echo "docs.sh: --name parts must not start with - (got '$name') — the filename would read as a flag" >&2
    exit 1 ;;
  esac
  case "$leaf" in
  -*)
    echo "docs.sh: --name parts must not start with - (got '$name') — the filename would read as a flag" >&2
    exit 1 ;;
  esac
  case "$subdir" in
  *[!abcdefghijklmnopqrstuvwxyz0123456789-]*)
    echo "docs.sh: --name parts must match [a-z0-9-]+ (got '$name')" >&2
    exit 1 ;;
  esac
  case "$leaf" in
  *[!abcdefghijklmnopqrstuvwxyz0123456789-]* | "")
    echo "docs.sh: --name parts must match [a-z0-9-]+ (got '$name')" >&2
    exit 1 ;;
  esac

  if [ "$leaf" = "architecture" ]; then
    echo "docs.sh: 'architecture' is the routing table itself, not a scaffoldable doc" >&2
    exit 1
  fi

  agent="$root/.agent"
  docs="$agent/docs"
  doc="$docs/$filename"
  arch="$docs/architecture.md"

  if [ ! -d "$agent" ]; then
    echo "docs.sh: $agent does not exist — refusing to write outside an initialized node" >&2
    exit 1
  fi
  if [ -e "$doc" ]; then
    echo "docs.sh: $doc already exists — refusing to overwrite" >&2
    exit 1
  fi
  if [ -e "$arch" ] && [ ! -w "$arch" ]; then
    echo "docs.sh: $arch is not writable — refusing to publish an unrouted document" >&2
    exit 1
  fi

  mkdir -p "$(dirname "$doc")"

  title=$(printf '%s' "$leaf" | tr '-' ' ' | awk '{for(i=1;i<=NF;i++){$i=toupper(substr($i,1,1)) substr($i,2)} print}')

  # A new doc is written against the code at HEAD, so it starts stamped there.
  # Outside a git repository with commits it starts unstamped instead.
  stamp_line=""
  new_sha=$(git -C "$root" rev-parse --short 'HEAD^{commit}' 2>/dev/null) && stamp_line="<!-- Checked: $new_sha -->"

  new_doc_tmp="$doc.new.tmp.$$"
  new_arch_tmp="$arch.new.tmp.$$"
  if {
    printf '<!-- Read when: %s -->\n' "$readwhen"
    [ -z "$stamp_line" ] || printf '%s\n' "$stamp_line"
    printf '# %s\n' "$title"
  } >"$new_doc_tmp"
  then :
  else
    echo "docs.sh: could not stage $doc — nothing was written" >&2
    rm -f "$new_doc_tmp"
    exit 1
  fi

  if [ -s "$arch" ]; then
    cat "$arch" >"$new_arch_tmp" || { rm -f "$new_doc_tmp" "$new_arch_tmp"; exit 1; }
  else
    cat >"$new_arch_tmp" <<'EOF'
# Architecture routing table
<!-- One entry per doc in this directory, in this format:

### `<file>`
- **Read when:** <hook — the same text as the doc's own "Read when:" header>
- **Sections:** <the doc's `## ` headings, separated by " · ">

Read when: is precision — skip the doc when the hook doesn't match. Sections: is recall — find the doc that holds a topic its hook never names. Refresh both when the doc changes: status.sh flags a hook that disagrees with the doc's own header, and a `## ` heading missing from Sections. A section entry may say more than its heading. It may not say less. A doc whose hook is unconditional ("ANY <area> work — check here before creating a new …") is a catalog. It loads for every task in its area, even when no hook matches.

The docs in this table are the node's design of record: a design fact, number, or open question lives in one of them, and a design change lands there. Material under `archive/` is superseded — never an entry here, never routed, and never cited as intent by a routed or always-loaded file. -->
EOF
  fi

  if {
    printf -- '\n### `%s`\n' "$filename"
    printf -- '- **Read when:** %s\n' "$readwhen"
    printf -- '- **Sections:**\n'
  } >>"$new_arch_tmp" && mv "$new_doc_tmp" "$doc" && mv "$new_arch_tmp" "$arch"; then
    echo "docs.sh: wrote $doc and added its routing entry to $arch"
    echo "docs.sh: agent-facing reference — facts as tables or one-fact-per-line bullets, prose only for the *why*, timeless, area traps under ## Gotchas. Restructuring changes shape, never content: no tightening or split may drop a name, value, command, path, or gotcha. Full contract: the preset's docs/ bullet."
    exit 0
  fi

  echo "docs.sh: could not publish the document and routing entry — removed $doc" >&2
  rm -f "$doc"
  rm -f "$new_doc_tmp" "$new_arch_tmp"
  exit 1
  ;;

sync)
  name=""
  name_supplied=0
  readwhen=""
  readwhen_supplied=0
  root="."
  while [ $# -gt 0 ]; do
    case "$1" in
    --name) need_value "$@"; name="$2"; name_supplied=1; shift 2 ;;
    --read-when) need_value "$@"; readwhen="$2"; readwhen_supplied=1; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --*) echo "docs.sh: unknown flag: $1" >&2; usage >&2; exit 1 ;;
    *) root="$1"; shift ;;
    esac
  done
  if [ "$name_supplied" -eq 0 ]; then
    [ "$readwhen_supplied" -eq 0 ] || { echo "docs.sh: --read-when needs the one doc it is for. Run this call again with --name <file under .agent/docs/>" >&2; exit 1; }
    arch="$root/.agent/docs/architecture.md"
    [ -f "$arch" ] || { echo "docs.sh: $arch does not exist, so no doc is routed. Route one with docs.sh sync --name <file> --read-when \"…\"" >&2; exit 1; }
    routed=$(awk '
      /^[[:space:]]*(```|~~~)/ { fence=!fence; next }
      fence { next }
      /<!--/ && /-->/ { next }
      /<!--/ { incm=1; next }
      incm { if ($0 ~ /-->/) incm=0; next }
      /^### `.*`[[:space:]]*$/ { p=$0; sub(/^### `/,"",p); sub(/`[[:space:]]*$/,"",p); if(!seen[p]++) print p }
    ' "$arch") || { echo "docs.sh: $arch could not be read. Check its permissions and run this call again" >&2; exit 1; }
    refused=0
    while IFS= read -r routed_name; do
      [ -n "$routed_name" ] || continue
      bash "${BASH_SOURCE[0]}" sync --name "$routed_name" "$root" </dev/null || refused=$((refused + 1))
    done <<EOF
$routed
EOF
    [ "$refused" -eq 0 ] || { echo "docs.sh: $refused of the routed docs could not be synced. Do what each line above says and run this call again" >&2; exit 1; }
    exit 0
  fi
  [ -n "$name" ] || { echo "docs.sh: --name is empty. Pass the file's path below .agent/docs/, or leave --name out to sync every routed doc" >&2; exit 1; }
  filename=$(doc_filename "$name") || { echo "docs.sh: --name must be a safe path under .agent/docs/ (got '$name'). Pass the file's path below .agent/docs/" >&2; exit 1; }
  [ "$readwhen_supplied" -eq 0 ] || validate_cell --read-when "$readwhen"
  docs="$root/.agent/docs"
  doc="$docs/$filename"
  arch="$docs/architecture.md"
  [ -f "$doc" ] && [ ! -L "$doc" ] || { echo "docs.sh: $doc is not a regular document. Pass a file under .agent/docs/, or remove its entry in architecture.md" >&2; exit 1; }
  if [ -L "$arch" ]; then
    echo "docs.sh: $arch is a symlink, so the routing table is ambiguous. Replace it with a regular file and run this call again" >&2
    exit 1
  fi
  if [ -e "$arch" ] && [ ! -f "$arch" ]; then
    echo "docs.sh: $arch is not a regular routing table. Replace it with a regular file and run this call again" >&2
    exit 1
  fi
  sync_root_phys=$(cd "$root" 2>/dev/null && pwd -P) || exit 1
  sync_parent_phys=$(cd "$(dirname "$doc")" 2>/dev/null && pwd -P) || exit 1
  case "$sync_parent_phys" in "$sync_root_phys"|"$sync_root_phys"/*) ;; *) echo "docs.sh: --name resolves outside the project. Pass a file under .agent/docs/" >&2; exit 1 ;; esac

  hook_count=$(head -n 5 "$doc" | grep -c '^<!-- Read when: .* -->$')
  [ "$hook_count" -le 1 ] || { echo "docs.sh: $doc has ambiguous Read when headers. Keep one and run this call again" >&2; exit 1; }
  existing_hook=""
  [ "$hook_count" -eq 0 ] || existing_hook=$(head -n 5 "$doc" | sed -n 's/^<!-- Read when: \(.*\) -->$/\1/p')
  if [ -z "$readwhen" ]; then
    [ "$hook_count" -eq 1 ] || { echo "docs.sh: $doc has no hook. Run docs.sh sync --name $filename with --read-when \"…\"" >&2; exit 1; }
    readwhen=$(head -n 5 "$doc" | sed -n 's/^<!-- Read when: \(.*\) -->$/\1/p')
  fi

  doc_tmp="$doc.sync.tmp.$$"
  if [ "$hook_count" -eq 1 ] && { [ "$readwhen_supplied" -eq 0 ] || [ "$readwhen" = "$existing_hook" ]; }; then
    cp "$doc" "$doc_tmp" || exit 1
  elif [ "$hook_count" -eq 1 ]; then
    HOOK="$readwhen" awk 'NR<=5 && !done && /^<!-- Read when: .* -->$/ { print "<!-- Read when: " ENVIRON["HOOK"] " -->"; done=1; next } {print}' "$doc" >"$doc_tmp" || exit 1
  else
    { printf '<!-- Read when: %s -->\n' "$readwhen"; cat "$doc"; } >"$doc_tmp" || exit 1
  fi
  sections=$(derive_sections "$doc_tmp") || { rm -f "$doc_tmp"; exit 1; }

  arch_tmp="$arch.sync.tmp.$$"
  if [ -f "$arch" ]; then
    entry_count=$(grep -Fxc "### \`$filename\`" "$arch")
  else
    entry_count=0
  fi
  [ "$entry_count" -le 1 ] || { rm -f "$doc_tmp"; echo "docs.sh: $arch has more than one entry for $filename. Keep one and run this call again" >&2; exit 1; }
  if [ "$entry_count" -eq 1 ]; then
    row_counts=$(FILE="$filename" awk '
      $0=="### `" ENVIRON["FILE"] "`" {inb=1; next}
      inb && /^### `/ {inb=0}
      inb && /^- \*\*Read when:\*\*/ {r++}
      inb && /^- \*\*Sections:\*\*/ {s++}
      END {print r+0, s+0}
    ' "$arch")
    set -- $row_counts
    [ "$1" -le 1 ] && [ "$2" -le 1 ] || { rm -f "$doc_tmp"; echo "docs.sh: $arch has ambiguous metadata rows for $filename. Keep one of each and run this call again" >&2; exit 1; }
    FILE="$filename" HOOK="$readwhen" SECTIONS="$sections" awk '
      function missing() {
        if(!rw) print "- **Read when:** " ENVIRON["HOOK"]
        if(!ss) print "- **Sections:** " ENVIRON["SECTIONS"]
      }
      $0=="### `" ENVIRON["FILE"] "`" { if(inb) missing(); inb=1; rw=ss=0; print; next }
      inb && /^### `/ { missing(); inb=0 }
      inb && /^- \*\*Read when:\*\*/ { if(!rw) print "- **Read when:** " ENVIRON["HOOK"]; rw=1; next }
      inb && /^- \*\*Sections:\*\*/ { if(!ss) print "- **Sections:** " ENVIRON["SECTIONS"]; ss=1; next }
      {print}
      END {if(inb) missing()}
    ' "$arch" >"$arch_tmp" || { rm -f "$doc_tmp" "$arch_tmp"; exit 1; }
  else
    if [ -f "$arch" ]; then cat "$arch" >"$arch_tmp"; else write_arch_header >"$arch_tmp"; fi
    { printf '\n### `%s`\n' "$filename"; printf '%s\n' "- **Read when:** $readwhen" "- **Sections:** $sections"; } >>"$arch_tmp"
  fi

  doc_backup="$doc.sync.backup.$$"
  cp "$doc" "$doc_backup" || { rm -f "$doc_tmp" "$arch_tmp"; exit 1; }
  if mv "$doc_tmp" "$doc" && mv "$arch_tmp" "$arch"; then
    rm -f "$doc_backup"
    printf 'synced\t.agent/docs/%s\t%s\n' "$filename" "$(git hash-object --no-filters -- "$doc")"
    exit 0
  fi
  mv "$doc_backup" "$doc" 2>/dev/null || :
  rm -f "$doc_tmp" "$arch_tmp"
  echo "docs.sh: sync could not publish both files, and the document was restored. Check that .agent/docs/ is writable and run this call again" >&2
  exit 1
  ;;

catalog)
  catalog=""
  name=""
  project_path=""
  when=""
  root="."
  while [ $# -gt 0 ]; do
    case "$1" in
    --catalog) need_value "$@"; catalog="$2"; shift 2 ;;
    --name) need_value "$@"; name="$2"; shift 2 ;;
    --path) need_value "$@"; project_path="$2"; shift 2 ;;
    --when) need_value "$@"; when="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --*) echo "docs.sh: unknown flag: $1" >&2; usage >&2; exit 1 ;;
    *) root="$1"; shift ;;
    esac
  done
  [ -n "$catalog" ] && [ -n "$name" ] && [ -n "$project_path" ] && [ -n "$when" ] || { echo "docs.sh: catalog requires --catalog, --name, --path, and --when" >&2; exit 1; }
  validate_cell --name "$name"
  validate_cell --path "$project_path"
  validate_cell --when "$when"
  case "$name" in *'`'*) echo "docs.sh: --name contains unsafe Markdown-table characters" >&2; exit 1 ;; esac
  case "$project_path" in /*|.|..|../*|*/../*|*/..|*/.|*'/./'*|./*|*'`'*) echo "docs.sh: --path must be a safe project-relative path" >&2; exit 1 ;; esac
  catfile=$(doc_filename "$catalog") || { echo "docs.sh: --catalog must name a file under .agent/docs/" >&2; exit 1; }
  catdoc="$root/.agent/docs/$catfile"
  [ -f "$catdoc" ] && [ ! -L "$catdoc" ] || { echo "docs.sh: $catdoc is not a regular catalog" >&2; exit 1; }
  root_phys=$(cd "$root" 2>/dev/null && pwd -P) || exit 1
  catalog_parent_phys=$(cd "$(dirname "$catdoc")" 2>/dev/null && pwd -P) || exit 1
  case "$catalog_parent_phys" in "$root_phys"|"$root_phys"/*) ;; *) echo "docs.sh: --catalog resolves outside the project" >&2; exit 1 ;; esac
  [ -e "$root/$project_path" ] || { echo "docs.sh: --path $project_path does not exist in the project" >&2; exit 1; }
  check_path="$root"
  old_ifs=$IFS
  IFS=/
  for path_part in $project_path; do
    check_path="$check_path/$path_part"
    if [ -L "$check_path" ]; then
      IFS=$old_ifs
      echo "docs.sh: --path must not traverse a symlink" >&2
      exit 1
    fi
  done
  IFS=$old_ifs
  if [ -d "$root/$project_path" ]; then path_phys=$(cd "$root/$project_path" 2>/dev/null && pwd -P) || exit 1
  else path_dir=$(dirname "$root/$project_path"); path_phys=$(cd "$path_dir" 2>/dev/null && pwd -P)/$(basename "$project_path") || exit 1
  fi
  case "$path_phys" in "$root_phys"|"$root_phys"/*) ;; *) echo "docs.sh: --path resolves outside the project" >&2; exit 1 ;; esac

  table_lines=$(awk '
    function trim(s){gsub(/^[[:space:]]+|[[:space:]]+$/,"",s); return s}
    function compatible(s, n,c){n=split(s,c,"|"); return n>=4 && tolower(trim(c[2])) ~ /^(block|symbol|name)$/ && tolower(trim(c[3]))=="path" && tolower(trim(c[4])) ~ /when/}
    function separator(s, n,c){n=split(s,c,"|"); return n>=4 && trim(c[2]) ~ /^:?-+:?$/ && trim(c[3]) ~ /^:?-+:?$/ && trim(c[4]) ~ /^:?-+:?$/}
    { if(previous && separator($0)) print NR-1; previous=compatible($0) }
  ' "$catdoc")
  table_count=$(printf '%s\n' "$table_lines" | awk 'NF{n++} END{print n+0}')
  [ "$table_count" -eq 1 ] || { echo "docs.sh: $catdoc must contain exactly one unambiguous Symbol/Path/When catalog table" >&2; exit 1; }
  table_start=$(printf '%s\n' "$table_lines" | awk 'NF{print; exit}')
  if ! START="$table_start" awk '
    function key(line, c,k){split(line,c,"|"); k=c[2]; gsub(/^[[:space:]`]+|[[:space:]`]+$/,"",k); return k}
    NR<ENVIRON["START"]+2 {next}
    /^\|/ {
      copy=$0; pipes=gsub(/\|/,"|",copy); if(pipes!=4) exit 3
      k=key($0); if(k in seen) exit 4; seen[k]=1; next
    }
    {exit 0}
  ' "$catdoc"; then
    echo "docs.sh: $catdoc has duplicate keys or an unsafe table row" >&2
    exit 1
  fi
  cat_tmp="$catdoc.catalog.tmp.$$"
  NAME="$name" PTH="$project_path" WHEN="$when" START="$table_start" awk '
    function key(line, c,n,k){n=split(line,c,"|"); k=c[2]; gsub(/^[[:space:]`]+|[[:space:]`]+$/,"",k); return k}
    NR==ENVIRON["START"] {intable=1; print; next}
    intable && /^\|/ {
      if(NR==ENVIRON["START"]+1) {print; next}
      if(key($0)==ENVIRON["NAME"]) {hits++; if(hits==1) print "| `" ENVIRON["NAME"] "` | `" ENVIRON["PTH"] "` | " ENVIRON["WHEN"] " |"; next}
      print; next
    }
    intable {if(!hits) print "| `" ENVIRON["NAME"] "` | `" ENVIRON["PTH"] "` | " ENVIRON["WHEN"] " |"; intable=0}
    {print}
    END {if(intable && !hits) print "| `" ENVIRON["NAME"] "` | `" ENVIRON["PTH"] "` | " ENVIRON["WHEN"] " |"; if(hits>1) exit 4}
  ' "$catdoc" >"$cat_tmp"
  cat_status=$?
  if [ "$cat_status" -eq 4 ]; then rm -f "$cat_tmp"; echo "docs.sh: duplicate catalog key: $name" >&2; exit 1; fi
  [ "$cat_status" -eq 0 ] || { rm -f "$cat_tmp"; exit 1; }
  mv "$cat_tmp" "$catdoc" || { rm -f "$cat_tmp"; exit 1; }
  printf 'cataloged\t%s\t%s\n' "$name" "$(git hash-object --no-filters -- "$catdoc")"
  exit 0
  ;;

check)
  name=""
  root="."
  while [ $# -gt 0 ]; do
    case "$1" in
    --name) need_value "$@"; name="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --*) echo "docs.sh: unknown flag: $1" >&2; usage >&2; exit 1 ;;
    *) root="$1"; shift ;;
    esac
  done
  [ -n "$name" ] || { echo "docs.sh: check requires --name <file>" >&2; exit 1; }
  filename=$(doc_filename "$name") || { echo "docs.sh: --name must be a safe path under .agent/docs/ (got '$name')" >&2; exit 1; }
  if [ "$filename" = architecture.md ]; then
    echo "docs.sh: architecture.md is the routing table, not a doc that cites code" >&2
    exit 1
  fi
  doc="$root/.agent/docs/$filename"
  [ -f "$doc" ] && [ ! -L "$doc" ] || { echo "docs.sh: $doc is not a regular document" >&2; exit 1; }
  check_root_phys=$(cd "$root" 2>/dev/null && pwd -P) || exit 1
  check_parent_phys=$(cd "$(dirname "$doc")" 2>/dev/null && pwd -P) || exit 1
  case "$check_parent_phys" in "$check_root_phys"/*) ;; *) echo "docs.sh: --name resolves outside the project" >&2; exit 1 ;; esac
  sha=$(git -C "$root" rev-parse --short 'HEAD^{commit}' 2>/dev/null) || {
    echo "docs.sh: check records a commit, and $root is not a git repository with commits — nothing was written" >&2
    exit 1
  }

  stamp_count=$(head -n 5 "$doc" | grep -c '^<!-- Checked: .* -->$')
  [ "$stamp_count" -le 1 ] || { echo "docs.sh: $doc has more than one Checked stamp — keep one, then rerun check" >&2; exit 1; }
  # The stamp replaces the old one in place, or sits on the line after the
  # Read when header, or opens a doc that has neither. head and tail copy the
  # rest of the doc byte for byte.
  if [ "$stamp_count" -eq 1 ]; then
    at=$(head -n 5 "$doc" | grep -n '^<!-- Checked: .* -->$' | head -n 1 | cut -d: -f1)
    keep=$((at - 1))
  else
    at=$(head -n 5 "$doc" | grep -n '^<!-- Read when: .* -->$' | head -n 1 | cut -d: -f1)
    [ -n "$at" ] || at=0
    keep=$at
  fi
  check_tmp="$doc.check.tmp.$$"
  if {
    [ "$keep" -eq 0 ] || head -n "$keep" "$doc" | awk 1
    printf '<!-- Checked: %s -->\n' "$sha"
    tail -n +$((at + 1)) "$doc"
  } >"$check_tmp" && mv "$check_tmp" "$doc"; then
    echo "docs.sh: stamped docs/$filename as checked at $sha"
    if [ -n "$(git -C "$root" status --porcelain -- . ':(exclude).agent' 2>/dev/null)" ]; then
      echo "docs.sh: the stamp records HEAD ($sha) — uncommitted changes outside .agent/ are not part of it, so restamp after committing them if this doc describes them"
    fi
    exit 0
  fi
  rm -f "$check_tmp"
  echo "docs.sh: could not write the stamp to $doc — the doc is unchanged" >&2
  exit 1
  ;;

route)
  query=""
  explain=0
  paths=()
  base=""
  base_given=0
  root="."
  while [ $# -gt 0 ]; do
    case "$1" in
    --query)
      [[ "${2-}" == *[![:space:]]* ]] && case "$2" in --paths|--base|--query|--explain|--help) false ;; esac \
        || da_refuse "--query needs a topic" "Pass quoted terms such as --query refunds" || exit
      query=$2; shift 2 ;;
    --explain) explain=1; shift ;;
    --paths)
      shift
      [ $# -gt 0 ] && case "$1" in --*) false ;; esac \
        || da_refuse "--paths needs at least one path" "Pass project-relative paths after it, then any other flag" || exit
      while [ $# -gt 0 ]; do
        case "$1" in --*) break ;; esac
        paths+=("$1")
        shift
      done ;;
    --base)
      [ $# -ge 2 ] && case "$2" in --*) false ;; esac \
        || da_refuse "--base needs a ref" "Pass the branch or commit the change started from, such as main" || exit
      base="$2"; base_given=1; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --*) da_refuse "unknown flag for route: $1" "Pass --paths <path>... or --base <ref>, as docs.sh --help shows" || exit ;;
    *) root="$1"; shift ;;
    esac
  done
  [ "$explain" = 0 ] || [ -n "$query" ] \
    || da_refuse "--explain needs a topic" "Pass --query with the topic to explain" || exit
  [ "${#paths[@]}" -gt 0 ] || [ "$base_given" -eq 1 ] || [ -n "$query" ] \
    || da_refuse "route needs a topic or paths" "Pass --query <terms>, --paths <path>... or --base <ref>" || exit
  [ -d "$root/.agent" ] \
    || da_refuse "no .agent directory at $root/.agent" "Run from the node's project root, or pass that root before --paths" || exit

  if [ -n "$query" ]; then
    node=$(da_node_dir "$root") || exit 1
    project_root=$(da_root "$root") || exit 1
    sources=$(da_project_sources "$root" "$node")
    sources_rc=$?
    case "$sources_rc" in 0|3) ;; *) exit 1 ;; esac
    (
      # Project sources come first, so they lead a guide with the same score.
      [ -z "$sources" ] || printf '%s\n' "$sources" | sed 's/^/PROJECT /'
      cd "$node" || exit 1
      for file in docs/*.md docs/*/*.md memory/*.md; do
        case "$file" in docs/architecture.md|docs/references/*|*/references/*) continue ;; esac
        [ -f "$file" ] || continue
        if [ -L "$file" ] || [ -L "${file%/*}" ] || [ -L "${file%%/*}" ] || [[ "$file" == *[[:cntrl:]]* ]]; then
          da_refuse "unsafe discovery path: $file" "Use regular files and directories inside the node" || exit
        fi
        printf '%s\n' "$file"
      done
    ) | (cd "$node" && QUERY="$query" PROJECT_ROOT="$project_root" awk -v explain="$explain" -v sources="${sources:+1}" -v skipped="$sources_rc" "$(da_stem_awk)"'
      BEGIN {
        filler = " a an the and or how what when why where which who do does did we i you my our is it to on of in for from at can could would should please not get me ok okay thanks now "
        words = split(ENVIRON["QUERY"], raw, /[[:space:]]+/)
        for (i = 1; i <= words; i++) {
          t = raw[i]
          sub(/^[("\047`[]+/, "", t)
          sub(/[])"\047`?!,;:.]+$/, "", t)
          if (t != "GET" && index(filler, " " tolower(t) " ")) continue
          t = tolower(t)
          sub(/^[.]agent\//, "", t)
          if (!length(t) || seen[t]++) continue
          term[++n] = t
          if (length(t) <= 2 && t ~ /^[a-z0-9]+$/)
            boundary[n] = "(^|[^a-z0-9_])" t "([^a-z0-9_]|$)"
          if (length(t) > 3 && t ~ /^[a-z]+$/) {
            base[n] = stem(t)
            ending[n] = base[n]
            if (sub(/y$/, "", base[n])) ending[n] = base[n] "(y|ys|ies|ied|ying)"
            else if (sub(/e$/, "", base[n])) ending[n] = base[n] "(e|es|ed|ing)"
            else ending[n] = ending[n] "(e|s|es|ed|ing)?"
            ending[n] = "(^|[^a-z0-9_])" ending[n] "([^a-z0-9_]|$)"
          }
        }
        # The closing lines name more kinds when project sources exist.
        remaining = 4000 - (sources || skipped ? 480 : 250)
        offer("Paths relative to .agent/" (sources ? ". PROJECT paths start at the project root" : ""), "header")
        if (explain) print "Distinct search terms: " n+0 >> "/dev/stderr"
      }
      function offer(text, kind, key) {
        if (length(text) + 1 > remaining) { omitted[kind]++; return }
        shown_kind[kind] = 1
        remaining -= length(text) + 1
        print text
        if (explain && key != "") print key, why[key] >> "/dev/stderr"
      }
      function scan(text, weight, field,    i, hits, candidate) {
        text = tolower(text)
        for (i = 1; i <= n; i++) {
          candidate = (field == "path" && term[i] ~ /^(docs|memory)\//) ? tolower(file) : text
          if (!index(candidate, term[i])) {
            if (base[i] == "" || !index(candidate, base[i]) || candidate !~ ending[i]) continue
          } else if (boundary[i] && candidate !~ boundary[i]) continue
          hits++
          if (weight > best[i]) {
            score += weight - best[i]
            best[i] = weight
            source[i] = field
          }
        }
        return hits * weight
      }
      {
        # A project source is evidence, so it has no hook and is never a catalog.
        project = index($0, "PROJECT ") == 1
        key = file = path = $0
        if (project) {
          guide = file
          sub(/^[^\t]*\t/, "", guide)
          sub(/\t.*/, "", key)
          file = substr(key, 9)
          path = ENVIRON["PROJECT_ROOT"] "/" file
        }
        for (i in best) delete best[i]
        score = peak = row = section = 0
        hook = heading = label = fence = ""
        line = file
        sub(project ? "^docs/" : "^[^/]*/", "", line)
        scan(line, 3, "path")
        while ((rc = getline line < path) > 0) {
          row++
          if (fence != "") {
            scan(line, 1, "body")
            if (match(line, /^ *(`+|~+)[ \t]*$/)) {
              marker = line
              gsub(/[ \t]/, "", marker)
              if (index(marker, fence) == 1) fence = ""
            }
            continue
          }
          if (match(line, /^ *(```+|~~~+)/)) {
            fence = substr(line, 1, RLENGTH)
            sub(/^ */, "", fence)
            continue
          }
          if (!project && file ~ /^docs\// && row <= 5 && hook == "" && line ~ /^<!-- Read when: .* -->$/) {
            hook = substr(line, 17, length(line) - 20)
            scan(hook, 3, "hook")
            continue
          }
          if (line ~ /^## / || (project && line ~ /^##+ /)) {
            heading = line
            sub(/^#+ /, "", heading)
            section = row
          }
          strength = (line ~ /^##? / || (project && line ~ /^#+ /)) ? scan(line, 3, "heading") : scan(line, 1, "body")
          if (strength > peak) {
            peak = strength
            at = section ? section : row
            label = heading
          }
        }
        close(path)
        if (rc < 0) exit 1
        if (explain) {
          fields["path"] = fields["hook"] = fields["heading"] = fields["body"] = 0
          for (i in best) fields[source[i]]++
          why[key] = (project ? "guide=" guide " " : "") "score=" score " path=" fields["path"] " hook=" fields["hook"] " heading=" fields["heading"] " body=" fields["body"]
        }
        if (!project && file ~ /^memory\//) {
          if (score) facts[score, ++nf[score]] = file
          next
        }
        have_docs = 1
        if (hook ~ /^ANY([[:space:]]|$)/) {
          offer("CATALOG: " file " | " hook, "catalogs", file)
          next
        }
        names[++count] = key
        rank[key] = score
        detail[key] = (project ? "PROJECT: " : "TOPIC: ") file (peak ? ":" at : "") (project ? "" : " | " hook) (label == "" ? "" : " | " label)
      }
      END {
        for (slot = 1; slot <= 6; slot++) {
          winner = ""
          for (j = 1; j <= count; j++)
            if (rank[names[j]] > rank[winner]) winner = names[j]
          if (!length(winner)) break
          offer(detail[winner], winner ~ /^PROJECT / ? "project sources" : "topics", winner)
          rank[winner] = -1
        }
        for (s = 3*n; s > 0; s--)
          for (j = 1; j <= nf[s]; j++) {
            fact = facts[s,j]
            offer("FACT: " fact, "facts", fact)
            have_match = 1
          }
        if (shown_kind["project sources"] && shown_kind["facts"])
          print "If a FACT disagrees with a PROJECT file, the file is the project\047s answer. Use it and report the difference."
        other = "Other docs/ (including weaker matches):"
        for (j = 1; j <= count; j++) {
          if (rank[names[j]] < 0) continue
          if (names[j] ~ /^PROJECT /) {
            if (rank[names[j]]) omitted["project sources"]++
            continue
          }
          name = substr(names[j], 6)
          if (length(other) + length(name) + 2 <= remaining) {
            other = other " " name
            shown++
          } else omitted["names"]++
        }
        if (shown) print other
        if (skipped) {
          printf "Some project sources were not searched, as the errors say. "
          incomplete = 1
        }
        for (kind in omitted) {
          printf "%d %s omitted. ", omitted[kind], kind
          if (explain) print omitted[kind], kind, "omitted" >> "/dev/stderr"
          incomplete = 1
        }
        if (!have_docs && have_match && !incomplete)
          print "Open the matching facts directly."
        else if (!have_docs)
          print "No area docs. Check memory.md for gaps or retry --query with narrower terms."
        else if (incomplete || slot == 1)
          print "Check docs/architecture.md and memory.md for gaps. Retry --query with narrower terms or use --paths."
        else print "Open the relevant sources directly. The full routing table is only for gaps."
      }
    ')
    result=("${PIPESTATUS[@]}")
    [ "${result[0]}" = 0 ] && [ "${result[1]}" = 0 ] \
      || da_refuse "could not search this node" "Check file access and read docs/architecture.md and memory.md directly" || exit
  fi

  # The changed set is the one review.sh inspects: the diff from the merge
  # base with HEAD, plus untracked files. A deleted path stays in, because a
  # doc citing it is a doc the change touched.
  if [ "$base_given" -eq 1 ]; then
    git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
      || da_refuse "--base reads git history, and $root is not in a git work tree" "Pass the changed paths with --paths instead" || exit
    # Git's empty tree is its own base, so a first commit can be looked up
    # as review.sh reviews it.
    if [ "$(git -C "$root" cat-file -t "$base" 2>/dev/null)" = tree ]; then
      merge_base=$base
    else
      merge_base=$(git -C "$root" merge-base "$base" HEAD 2>/dev/null) \
        || da_refuse "no merge base between '$base' and HEAD" "Pass a branch or commit that shares history with HEAD" || exit
    fi
    # --no-renames keeps a renamed file's old path, which a doc may cite.
    changed=$(set -o pipefail; git -C "$root" -c core.quotepath=false diff --no-renames --name-only --relative -z "$merge_base" -- | tr '\0' '\n') \
      || da_refuse "git diff against $merge_base failed" "Check that $root is readable and run this call again" || exit
    untracked=$(set -o pipefail; git -C "$root" ls-files --others --exclude-standard -z | tr '\0' '\n') \
      || da_refuse "could not list the untracked files under $root" "Check that $root is readable and run this call again" || exit
    while IFS= read -r p; do
      [ -n "$p" ] && paths+=("$p")
    done <<EOF
$changed
$untracked
EOF
  fi
  [ "${#paths[@]}" -gt 0 ] || exit 0
  [ -d "$root/.agent/docs" ] || exit 0

  # Routed docs are the ones status.sh routes: docs/*.md and docs/*/*.md, but
  # not architecture.md or references/. A citation names a path as written
  # from the project root or from the doc's folder, and a cited directory,
  # written with a slash, takes every path under it.
  # The paths go through a file: an environment string has a size limit,
  # and past it awk would not start.
  wanted=$(mktemp "${TMPDIR:-/tmp}/docs-route.XXXXXX") \
    || da_refuse "could not create a temporary file" "Check that the temporary folder is writable, then run this call again" || exit
  trap 'rm -f "$wanted"' EXIT
  printf '%s\n' "${paths[@]}" >"$wanted" \
    || da_refuse "could not write the temporary path list" "Check that the temporary folder is writable, then run this call again" || exit
  docs="$root/.agent/docs"
  for doc in "$docs"/*.md "$docs"/*/*.md; do
    [ -f "$doc" ] || continue
    rel=${doc#"$docs"/}
    [ "$rel" = architecture.md ] && continue
    case "$rel" in references/* | */references/*) continue ;; esac
    docdir=.agent/docs
    case "$rel" in */*) docdir=".agent/docs/${rel%/*}" ;; esac
    (set -o pipefail; da_doc_citations "$doc" | ROUTE_FILE="$doc" ROUTE_DOC="docs/$rel" ROUTE_DIR="$docdir" ROUTE_PATHS="$wanted" awk '
      function norm(p,   k, i, n, seg, part, out) {
        k = split(p, seg, "/")
        n = 0
        for (i = 1; i <= k; i++) {
          if (seg[i] == "" || seg[i] == ".") continue
          if (seg[i] == "..") { if (n == 0) return ""; n--; continue }
          part[++n] = seg[i]
        }
        out = part[1]
        for (i = 2; i <= n; i++) out = out "/" part[i]
        return n ? out : ""
      }
      BEGIN {
        f = ENVIRON["ROUTE_FILE"]
        for (i = 1; i <= 5 && (getline line < f) > 0; i++)
          if (!found && line ~ /^<!-- Read when: .* -->$/) { found = 1; hook = substr(line, 17, length(line) - 20) }
        close(f)
        pf = ENVIRON["ROUTE_PATHS"]
        while ((getline line < pf) > 0) {
          g = norm(line)
          if (g == "") continue
          want[g] = 1
          while (sub(/\/[^\/]*$/, "", g)) under[g] = 1
        }
      }
      {
        for (b = 0; b < 2; b++) {
          n = norm(b ? ENVIRON["ROUTE_DIR"] "/" $0 : $0)
          if (n == "" || n == ".agent" || n == ".git" || index(n, ".agent/") == 1 || index(n, ".git/") == 1) continue
          # A bare word such as `src` is prose, not a cited directory.
          if ((n in under) && index($0, "/")) hit = n "/"
          else if (n in want) hit = n (/\/$/ ? "/" : "")
          else continue
          if (!(hit in shown)) print "ROUTE: " ENVIRON["ROUTE_DOC"] " | " hook " | " hit
          shown[hit] = 1
        }
      }
    ') || da_refuse "could not read the citations of docs/$rel" "Check that the doc is readable, then run this call again" || exit
  done
  exit 0
  ;;

rehook)
  name=""
  readwhen=""
  root="."
  while [ $# -gt 0 ]; do
    case "$1" in
    --name)
      need_value "$@"
      name="$2"; shift 2 ;;
    --read-when)
      need_value "$@"
      readwhen="$2"; shift 2 ;;
    -h | --help)
      usage; exit 0 ;;
    --*)
      echo "docs.sh: unknown flag: $1" >&2; usage >&2; exit 1 ;;
    *)
      root="$1"; shift ;;
    esac
  done
  if [ -z "$name" ] || [ -z "$readwhen" ]; then
    echo "docs.sh: --name and --read-when are both required" >&2
    usage >&2
    exit 1
  fi
  nl='
'
  case "$readwhen" in
  *"$nl"*)
    echo "docs.sh: --read-when must be single-line" >&2
    exit 1 ;;
  *"|"*)
    echo "docs.sh: --read-when must not contain | — it becomes a routing-table cell" >&2
    exit 1 ;;
  *"-->"*)
    echo "docs.sh: --read-when must not contain --> — it would close the \"Read when:\" header comment early" >&2
    exit 1 ;;
  esac
  case "$name" in
  *.md) filename="$name" ;;
  *) filename="$name.md" ;;
  esac
  case "$filename" in
  /* | ../* | */../* | *"$nl"*)
    echo "docs.sh: --name must be a path under .agent/docs/ (got '$name')" >&2
    exit 1 ;;
  esac
  docs="$root/.agent/docs"
  doc="$docs/$filename"
  arch="$docs/architecture.md"
  if [ ! -s "$doc" ]; then
    echo "docs.sh: $doc does not exist — rehook edits an existing doc; use new to create one" >&2
    exit 1
  fi
  if ! head -n 5 "$doc" | grep -qF "Read when:"; then
    echo "docs.sh: $doc has no \"Read when:\" header in its first five lines — add one by hand, then rehook" >&2
    exit 1
  fi
  if [ ! -s "$arch" ] || ! grep -qF "### \`$filename\`" "$arch"; then
    echo "docs.sh: $arch has no entry for $filename — add the routing entry first" >&2
    exit 1
  fi
  HOOK="$readwhen" awk '
    NR <= 5 && !done && /<!-- Read when: .* -->$/ { print "<!-- Read when: " ENVIRON["HOOK"] " -->"; done = 1; next }
    { print }
  ' "$doc" >"$doc.rehook.tmp" || { rm -f "$doc.rehook.tmp"; exit 1; }
  HOOK="$readwhen" FILE="$filename" awk '
    $0 == "### `" ENVIRON["FILE"] "`" { inb = 1; print; next }
    inb && index($0, "### ") == 1 { inb = 0 }
    inb && /^- \*\*Read when:\*\* / { print "- **Read when:** " ENVIRON["HOOK"]; inb = 0; next }
    { print }
  ' "$arch" >"$arch.rehook.tmp" || { rm -f "$doc.rehook.tmp" "$arch.rehook.tmp"; exit 1; }
  if ! grep -qF -- "- **Read when:** $readwhen" "$arch.rehook.tmp"; then
    rm -f "$doc.rehook.tmp" "$arch.rehook.tmp"
    echo "docs.sh: could not find a \"- **Read when:**\" line under the $filename entry in $arch — nothing was changed" >&2
    exit 1
  fi
  rehook_backup="$doc.rehook.backup.$$"
  cp "$doc" "$rehook_backup" || { rm -f "$doc.rehook.tmp" "$arch.rehook.tmp"; exit 1; }
  mv "$doc.rehook.tmp" "$doc" && mv "$arch.rehook.tmp" "$arch" || {
    mv "$rehook_backup" "$doc" 2>/dev/null || :
    rm -f "$doc.rehook.tmp" "$arch.rehook.tmp"
    echo "docs.sh: rehook could not publish both files; the document was restored" >&2
    exit 1
  }
  rm -f "$rehook_backup"
  echo "docs.sh: rehooked docs/$filename — header and routing row now read: $readwhen"
  exit 0
  ;;

"")
  usage >&2
  exit 1
  ;;

*)
  echo "docs.sh: unknown command: $cmd" >&2
  usage >&2
  exit 1
  ;;
esac
