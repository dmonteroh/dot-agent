#!/usr/bin/env bash

# Shared runtime primitives.  Sourcing this file deliberately installs no traps.

da_timed() {
  local enabled=$1 TIMEFORMAT="TIMING: $2 %3R s"
  shift 2
  if [ "$enabled" = 1 ]; then
    time "$@"
  else
    "$@"
  fi
}

# da_refuse WHAT NEXT_STEP [STATUS]: the message a script ends on when it
# declines. One line with the next step last, because callers pipe helpers
# through tail, head, and grep, and a second line can be cut from its first.
da_refuse() {
  [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "runtime.sh: da_refuse needs what was refused and the next step" >&2; return 2; }
  printf '%s: %s. %s\n' "${0##*/}" "$1" "$2" >&2
  return "${3:-1}"
}

da_root() {
  [ "$#" -eq 1 ] || { echo "runtime.sh: da_root needs one argument" >&2; return 2; }
  [ -d "$1" ] || { echo "runtime.sh: not a directory: $1. Pass the folder that holds .agent/ as the last argument" >&2; return 2; }
  (CDPATH='' cd -- "$1" 2>/dev/null && pwd -P) || {
    echo "runtime.sh: cannot resolve root: $1. Pass a folder this user can read as the last argument" >&2
    return 2
  }
}

da__git_common_dir() {
  (CDPATH='' cd -- "$1" 2>/dev/null && da_gc=$(git rev-parse --git-common-dir 2>/dev/null) \
    && CDPATH='' cd -- "$da_gc" 2>/dev/null && pwd -P)
}

# The header contracts of the two files a track-shared node keeps out of Git.
da_log_header() {
  cat <<'EOF'
# Session log
<!-- One entry per turn that changed files, newest last. Format: - [YYYY-MM-DD] (tool) <task, area, outcome — ≤25 words>. verify: pass|fail|n/a. The summary text never contains `verify:`; log.sh stamps the tag from --verify and rejects a summary that carries one. Append the model to the tool tag when the harness states one — (claude/sonnet). Never guess it. The verify tag records the observed check outcome. Name pre-existing failures in the summary without changing a failed check into a pass. No file lists, SHAs, test counts, reviewer verdicts, or narrative. Preferred writer: .agent/scripts/log.sh, which stamps the date and enforces the ceiling. With log.conf's LOG_INCLUDE_BRANCH=true it also stamps `branch: <name>.` before verify, read from git, and `log.sh --session <id>` stamps `session: <id>.` after it. -->
EOF
}

da_memory_header() {
  cat <<'EOF'
# Memory
<!-- Index only, one line per fact file, newest last. Reorder by relevance only when grooming. Format: - [Title](memory/slug.md) — hook. No prose, no facts inline: a fact that lives only as a line here and not as its own file under memory/ is not recorded. Delete the line when its file is deleted. Preferred writer: .agent/scripts/memory.sh new (scaffolds the fact file and its index line together). This contract covers memory/ too, so fact files carry no header of their own. Each holds one durable fact under date, scope, and type frontmatter. Keep a fact only if work in this node changes when it is true: one carried in from another repo or a migration earns its place again or is dropped. Before writing, search purpose, rules, routed docs, source, and existing facts. If one already states it, update that source or its routing, write no fact, and say which source states it. A defect fixed in the harness or a tool creates no compensating fact. Two halves that would be superseded at different times are two files. Supersede in place with .agent/scripts/memory.sh supersede --slug <slug> --fact "…", which rewrites the fact, restamps the date, and keeps the filename. No dated narratives, no command output, no history. As small as the fact allows. Stable knowledge about how the system works goes to docs/ without a pointer fact; architecture.md already routes it. type: reference points outward at a URL, dashboard, ticket, or spec the node does not own: checked for reachability, not superseded like a fact. -->
EOF
}

# da_private_unmade NODE FILE: succeeds when FILE, memory.md or session-log.md,
# is absent from the .agent directory NODE because this clone has not written
# it yet. Git never carries either file under track-shared. A missing index
# beside existing facts is damage, and so is a missing file in any other mode.
da_private_unmade() {
  [ "$#" -eq 2 ] || { echo "runtime.sh: da_private_unmade needs a node and a file name" >&2; return 2; }
  [ ! -e "$1/$2" ] && [ ! -L "$1/$2" ] || return 1
  grep -m1 '^  mode:' "$1/purpose.md" 2>/dev/null | grep -Eq '^  mode:[[:space:]]*track-shared([[:space:]]|$)' || return 1
  [ "$2" != memory.md ] || ! ls "$1"/memory/*.md >/dev/null 2>&1
}

# da_make_private NODE FILE: writes that file with its header when it is
# unmade, and succeeds when another call has just written it. A link appears
# whole and never replaces a file, so no caller can lose another's first line.
da_make_private() {
  da_private_unmade "$@" || { [ "$#" -eq 2 ] && [ -f "$1/$2" ]; return; }
  da_mp_temp="$1/.$2.new.$$"
  case "$2" in
  memory.md) da_memory_header >"$da_mp_temp" ;;
  session-log.md) da_log_header >"$da_mp_temp" ;;
  *) return 2 ;;
  esac && { ln "$da_mp_temp" "$1/$2" 2>/dev/null || mv -n "$da_mp_temp" "$1/$2" 2>/dev/null; }
  rm -f "$da_mp_temp"
  [ -f "$1/$2" ]
}

# da_node_home ROOT: the physical checkout whose .agent holds ROOT's session
# log, memory, and state. That is ROOT, except in a linked worktree whose
# .agent has no session log of its own: Git checks out only a node's tracked
# files, or none, so the main checkout holds the rest, and the session's
# record belongs there. A worktree with its own log is a worker's copy.
da_node_home() {
  [ "$#" -eq 1 ] || { echo "runtime.sh: da_node_home needs one argument" >&2; return 2; }
  da_nh_root=$(da_root "$1") || return
  if [ -L "$da_nh_root/.agent" ] || [ -f "$da_nh_root/.agent/session-log.md" ]; then
    printf '%s\n' "$da_nh_root"
    return 0
  fi
  da_nh_top=$(CDPATH='' cd -- "$da_nh_root" 2>/dev/null && da_t=$(git rev-parse --show-toplevel 2>/dev/null) \
    && CDPATH='' cd -- "$da_t" 2>/dev/null && pwd -P) || da_nh_top=""
  da_nh_common=$(da__git_common_dir "$da_nh_root") || da_nh_common=""
  da_nh_main=${da_nh_common%/.git}
  if [ "$da_nh_top" = "$da_nh_root" ] && [ "${da_nh_common##*/}" = .git ] && [ "$da_nh_main" != "$da_nh_root" ] \
    && [ ! -L "$da_nh_main/.agent" ] && [ -f "$da_nh_main/.agent/purpose.md" ] \
    && { [ -f "$da_nh_main/.agent/session-log.md" ] || da_private_unmade "$da_nh_main/.agent" session-log.md; }; then
    printf '%s\n' "$da_nh_main"
    return 0
  fi
  printf '%s\n' "$da_nh_root"
}

# da_record_root ROOT: ROOT as given, or the main checkout when ROOT is a
# linked worktree that uses its node. Scripts that only read or write node
# records call this, so a refusal about any other ROOT keeps its spelling.
da_record_root() {
  [ "$#" -eq 1 ] || { echo "runtime.sh: da_record_root needs one argument" >&2; return 2; }
  if [ -d "$1" ]; then
    da_rr_home=$(da_node_home "$1") || return
    if [ "$da_rr_home" != "$(da_root "$1")" ]; then
      printf '%s\n' "$da_rr_home"
      return 0
    fi
  fi
  printf '%s\n' "$1"
}

# The physical node directory of a project root. A checkout may hold .agent as
# a symlink to the node of another checkout of the same Git repository, as an
# orchestrator links it into worker worktrees: that is a shared node, and its
# writers write the target under the target's own locks. Any other symlink is
# refused, so a stray link cannot send node writes or private state into
# another project or into a directory that is not a node.
da_node_dir() {
  [ "$#" -eq 1 ] || { echo "runtime.sh: da_node_dir needs one argument" >&2; return 2; }
  da_nd_root=$(da_root "$1") || return
  if [ ! -L "$da_nd_root/.agent" ]; then
    da_nd_home=$(da_node_home "$da_nd_root") || return
    printf '%s\n' "$da_nd_home/.agent"
    return 0
  fi
  da_nd_target=$(CDPATH='' cd -- "$da_nd_root/.agent" 2>/dev/null && pwd -P) || {
    echo "runtime.sh: refusing symlink .agent directory that does not resolve to a directory: $da_nd_root/.agent. Replace the link with a node, or with a link to the .agent of another checkout of this repository" >&2
    return 2
  }
  if [ "${da_nd_target##*/}" != .agent ] || [ ! -f "$da_nd_target/purpose.md" ]; then
    echo "runtime.sh: refusing symlink .agent directory whose target is not a node: $da_nd_root/.agent -> $da_nd_target. Replace the link with a node, or with a link to the .agent of another checkout of this repository" >&2
    return 2
  fi
  da_nd_here=$(da__git_common_dir "$da_nd_root") || da_nd_here=
  da_nd_there=$(da__git_common_dir "${da_nd_target%/*}") || da_nd_there=
  if [ -z "$da_nd_here" ] || [ "$da_nd_here" != "$da_nd_there" ]; then
    echo "runtime.sh: refusing symlink .agent directory that names a node outside this Git repository: $da_nd_root/.agent -> $da_nd_target. Replace the link with a node, or with a link to the .agent of another checkout of this repository" >&2
    return 2
  fi
  printf '%s\n' "$da_nd_target"
}

# Succeeds when root's .agent is an accepted link to another checkout's node,
# or root is a linked worktree that uses the main checkout's node.
da_node_shared() {
  [ "$#" -eq 1 ] || { echo "runtime.sh: da_node_shared needs one argument" >&2; return 2; }
  da_ns_root=$(da_root "$1") || return
  if [ -L "$da_ns_root/.agent" ]; then
    da_node_dir "$da_ns_root" >/dev/null 2>&1
    return
  fi
  [ "$(da_node_home "$da_ns_root" 2>/dev/null)" != "$da_ns_root" ]
}

da_state_dir() {
  [ "$#" -eq 1 ] || { echo "runtime.sh: da_state_dir needs one argument" >&2; return 2; }
  da_sd_node=$(da_node_dir "$1") || return
  da_sd_path="$da_sd_node/.state"
  if [ -L "$da_sd_path" ]; then
    echo "runtime.sh: refusing symlink state directory: $da_sd_path. Inspect that path, then run this call again" >&2
    return 2
  fi
  (umask 077 && mkdir -p -- "$da_sd_path") || {
    echo "runtime.sh: cannot create state directory: $da_sd_path. Inspect that path, then run this call again" >&2
    return 2
  }
  [ -d "$da_sd_path" ] && [ ! -L "$da_sd_path" ] || {
    echo "runtime.sh: state path is not a physical directory: $da_sd_path. Inspect that path, then run this call again" >&2
    return 2
  }
  chmod 700 "$da_sd_path" 2>/dev/null || :
  da_sd_ignore="$da_sd_path/.gitignore"
  if [ -L "$da_sd_ignore" ]; then
    echo "runtime.sh: refusing symlink self-ignore file: $da_sd_ignore. Inspect that path, then run this call again" >&2
    return 2
  fi
  if [ -e "$da_sd_ignore" ]; then
    [ "$(cat -- "$da_sd_ignore" 2>/dev/null)" = '*' ] || {
      echo "runtime.sh: unsafe self-ignore file: $da_sd_ignore. Inspect that path, then run this call again" >&2
      return 2
    }
  else
    # Renamed into place whole, so a call racing this one never reads it empty.
    (umask 077; printf '*\n' >"$da_sd_ignore.$$" && mv -f "$da_sd_ignore.$$" "$da_sd_ignore") 2>/dev/null || {
      rm -f "$da_sd_ignore.$$"
      echo "runtime.sh: cannot write self-ignore file: $da_sd_ignore. Inspect that path, then run this call again" >&2
      return 2
    }
  fi
  printf '%s\n' "$da_sd_path"
}

da__excluded_path() {
  da_ep_root=$1 da_ep_path=$2
  case "$da_ep_path" in
    .git | .git/* | .agent/session-log.md | .agent/.session-log.checkpoint.* | .agent/indexes | .agent/indexes/* | .agent/.state | .agent/.state/* | .agent/*-log.tmp | .agent/*-log.tmp.*)
      return 0 ;;
  esac
  if [ "$da_ep_path" = .agent/rules/learned.md ] \
    && [ -d "$da_ep_root/.agent/rules/learned" ] \
    && grep -qF '<!-- Generated by index.sh from rules/learned/' "$da_ep_root/$da_ep_path" 2>/dev/null; then
    return 0
  fi
  return 1
}

# Sets REPLY to its arguments as one line of tab-separated fields. printf %q
# would spell a non-ASCII name differently in another locale.
da__line() {
  REPLY=
  for da_ln_field in "$@"; do
    da_ln_field=${da_ln_field//\\/\\\\}
    da_ln_field=${da_ln_field//$'\n'/\\n}
    da_ln_field=${da_ln_field//$'\t'/\\t}
    REPLY="$REPLY$da_ln_field"$'\t'
  done
}

# Bound direct argv size. xargs can split longer lists without losing path order.
da_hash_files() {
  [ "$#" -gt 0 ] || return 0
  local LC_ALL=C IFS=' '
  local paths="$*"
  if [ "${#paths}" -lt 65536 ]; then
    git hash-object --no-filters -- "$@"
  else
    (set -o pipefail; printf '%s\0' "$@" | xargs -0 git hash-object --no-filters --)
  fi
}

da__flush_files() {
  local hashes hash rel mode i=0
  [ "${#files[@]}" -gt 0 ] || return 0
  hashes=$(da_hash_files "${files[@]}") || return 1
  while IFS= read -r hash; do
    [ "$i" -lt "${#files[@]}" ] && [ -n "$hash" ] || return 1
    rel=${files[$i]#"$root"/}
    mode=${modes[$i]}
    printf 'F\0%s\0%s\0%s\0' "$rel" "$mode" "$hash" || return 1
    if [ -n "$lines" ]; then
      da__line "$rel" "file $mode $hash"
      printf '%s\n' "$REPLY" >>"$lines" || return 1
    fi
    i=$((i + 1))
  done <<<"$hashes"
  [ "$i" -eq "${#files[@]}" ] || return 1
  files=() modes=()
}

# ROOT DELIMITER CONTENT_LINES: append fingerprint records to stdout. Git
# supplies NUL-separated names; non-Git discovery rejects names with newlines.
da__hash_paths() {
  local root=$1 delimiter=$2 lines=$3 rel rest part prefix target
  local -a files=() modes=()
  while IFS= read -r -d "$delimiter" rel; do
    if [ -n "$delimiter" ]; then
      while [ "${rel#./}" != "$rel" ]; do rel=${rel#./}; done
    fi
    da__excluded_path "$root" "$rel" && continue
    rest=$rel prefix=
    while [ "${rest#*/}" != "$rest" ]; do
      part=${rest%%/*}
      rest=${rest#*/}
      prefix=${prefix:+$prefix/}$part
      if [ -L "$root/$prefix" ]; then
        da__flush_files || return 1
        target=$(readlink "$root/$prefix") || return 1
        printf 'A\0%s\0%s\0%s\0' "$rel" "$prefix" "$target" || return 1
        continue 2
      fi
    done
    if [ ! -L "$root/$rel" ] && [ -f "$root/$rel" ]; then
      files+=("$root/$rel")
      if [ -x "$root/$rel" ]; then modes+=(1); else modes+=(0); fi
      # Bound memory and the wait between classifying a file and opening it.
      if [ "${#files[@]}" -ge 256 ]; then da__flush_files || return 1; fi
      continue
    fi
    da__flush_files || return 1
    if [ -L "$root/$rel" ]; then
      target=$(readlink "$root/$rel") || return 1
      printf 'L\0%s\0%s\0' "$rel" "$target" || return 1
      if [ -n "$lines" ]; then
        da__line "$rel" "link $target"
        printf '%s\n' "$REPLY" >>"$lines" || return 1
      fi
    elif [ -e "$root/$rel" ]; then
      printf 'O\0%s\0' "$rel" || return 1
    else
      printf 'M\0%s\0' "$rel" || return 1
    fi
  done
  da__flush_files
}

# da_fingerprint ROOT [FILE]: a digest of the current inputs. In a Git root, FILE
# receives a second digest from the same pass: the content of the tracked and
# unignored files alone, with no commit and no index in it, so the same work
# reads alike before and after it is committed. A missing file and a path behind
# a link are left out, because the commit that records them drops their index
# entries.
da_fingerprint() {
  [ "$#" -eq 1 ] || [ "$#" -eq 2 ] || { echo "runtime.sh: da_fingerprint needs one or two arguments" >&2; return 2; }
  da_fp_content_out=${2-}
  da_fp_root=$(da_root "$1") || return
  da_fp_tmp=$(mktemp "${TMPDIR:-/tmp}/da-fingerprint.XXXXXX") || {
    echo "runtime.sh: cannot create fingerprint temporary file" >&2
    return 2
  }
  da_fp_list=$(mktemp "${TMPDIR:-/tmp}/da-paths.XXXXXX") || {
    rm -f "$da_fp_tmp"; echo "runtime.sh: cannot create path-list temporary file" >&2; return 2;
  }
  : >"$da_fp_tmp"
  da_fp_rc=0
  da_fp_lines=
  if [ -n "$da_fp_content_out" ]; then
    da_fp_lines=$(mktemp "${TMPDIR:-/tmp}/da-content.XXXXXX") || {
      rm -f "$da_fp_tmp" "$da_fp_list"; echo "runtime.sh: cannot create content temporary file. Check that the temporary folder is writable, then run this call again" >&2; return 2
    }
  fi
  printf 'root\0%s\0' "$da_fp_root" >>"$da_fp_tmp"
  da_fp_config=${DA_VERIFY_CONFIG:-.agent/scripts/verify.conf}
  da_fp_driver=${DA_CHECK_DRIVER:-.agent/scripts/checks.sh}
  for da_fp_required in "$da_fp_config" "$da_fp_driver"; do
    case "$da_fp_required" in '' | /* | *'/../'* | ../* | */.. | *'//'*) da_fp_rc=1; break ;; esac
  done
  if git -C "$da_fp_root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    da_fp_head=$(git -C "$da_fp_root" rev-parse --verify HEAD 2>/dev/null || printf 'unborn')
    printf 'git\0%s\0' "$da_fp_head" >>"$da_fp_tmp"
    git -C "$da_fp_root" ls-files --stage -z >"$da_fp_list" || da_fp_rc=1
    if [ "$da_fp_rc" -eq 0 ]; then
      while IFS= read -r -d '' da_fp_entry; do
        case "$da_fp_entry" in *$'\t'*) ;; *) da_fp_rc=1; break ;; esac
        da_fp_meta=${da_fp_entry%%$'\t'*}
        da_fp_path=${da_fp_entry#*$'\t'}
        da_fp_stage=${da_fp_meta##* }
        case "$da_fp_stage" in
          0) ;;
          *) echo "runtime.sh: unresolved index stage for: $da_fp_path" >&2; da_fp_rc=1; break ;;
        esac
        da__excluded_path "$da_fp_root" "$da_fp_path" && continue
        printf 'I\0%s\0%s\0' "$da_fp_meta" "$da_fp_path" || { da_fp_rc=1; break; }
        case "$da_fp_meta" in
          160000\ *)
            da_fp_sub_probe=$da_fp_path
            da_fp_sub_symlink=0
            while :; do
              if [ -L "$da_fp_root/$da_fp_sub_probe" ]; then
                da_fp_sub_symlink=1
                break
              fi
              case "$da_fp_sub_probe" in
                */*) da_fp_sub_probe=${da_fp_sub_probe%/*} ;;
                *) break ;;
              esac
            done
            if [ "$da_fp_sub_symlink" -eq 1 ]; then
              # da__hash_paths records the exact link boundary later.  This
              # marker makes explicit that no repository beyond it was read.
              printf 'SL\0%s\0' "$da_fp_path" || { da_fp_rc=1; break; }
            elif [ -d "$da_fp_root/$da_fp_path" ]; then
              da_fp_sub_root=$(da_root "$da_fp_root/$da_fp_path") || { da_fp_rc=1; break; }
              da_fp_sub_top=$(git -C "$da_fp_sub_root" rev-parse --show-toplevel 2>/dev/null || :)
              if [ -n "$da_fp_sub_top" ]; then
                da_fp_sub_top=$(da_root "$da_fp_sub_top") || { da_fp_rc=1; break; }
              fi
              if [ "$da_fp_sub_top" = "$da_fp_sub_root" ]; then
                da_fp_sub_digest=$(
                  trap - EXIT HUP INT TERM
                  da_fingerprint "$da_fp_sub_root" ${da_fp_lines:+"$da_fp_lines.sub"}
                ) || { da_fp_rc=1; break; }
                printf 'SR\0%s\0%s\0' "$da_fp_path" "$da_fp_sub_digest" || { da_fp_rc=1; break; }
                if [ -n "$da_fp_lines" ]; then
                  da__line "$da_fp_path" submodule "$(cat "$da_fp_lines.sub")"
                  printf '%s\n' "$REPLY" >>"$da_fp_lines" || { da_fp_rc=1; break; }
                fi
              elif [ ! -e "$da_fp_sub_root/.git" ]; then
                # Do not mistake the parent repository reported by Git for an
                # uninitialized submodule checkout.
                if ! da_fp_sub_contents=$(find "$da_fp_sub_root" -mindepth 1 -print -quit 2>/dev/null); then
                  echo "runtime.sh: cannot inspect uninitialized submodule: $da_fp_path" >&2
                  da_fp_rc=1
                  break
                elif [ -n "$da_fp_sub_contents" ]; then
                  echo "runtime.sh: unsupported nonempty uninitialized submodule: $da_fp_path" >&2
                  da_fp_rc=1
                  break
                else
                  printf 'SU\0%s\0' "$da_fp_path" || { da_fp_rc=1; break; }
                fi
              else
                echo "runtime.sh: unsupported submodule boundary: $da_fp_path" >&2
                da_fp_rc=1
                break
              fi
            else
              printf 'SU\0%s\0' "$da_fp_path" || { da_fp_rc=1; break; }
            fi
            ;;
        esac
      done <"$da_fp_list" >>"$da_fp_tmp" || da_fp_rc=1
    fi
    if [ "$da_fp_rc" -eq 0 ]; then
      git -C "$da_fp_root" ls-files -co --exclude-standard -z >"$da_fp_list" || da_fp_rc=1
    fi
    if [ "$da_fp_rc" -eq 0 ]; then
      da__hash_paths "$da_fp_root" '' "$da_fp_lines" <"$da_fp_list" >>"$da_fp_tmp" || da_fp_rc=1
    fi
    if [ "$da_fp_rc" -eq 0 ] && [ -n "$da_fp_lines" ]; then
      LC_ALL=C sort -u "$da_fp_lines" -o "$da_fp_lines" && git hash-object --no-filters -- "$da_fp_lines" >"$da_fp_content_out" || da_fp_rc=1
    fi
    if [ "$da_fp_rc" -eq 0 ]; then
      : >"$da_fp_list"
      git -C "$da_fp_root" ls-files --others --ignored --exclude-standard -z -- .agent \
        >>"$da_fp_list" || da_fp_rc=1
      printf '%s\0%s\0' "$da_fp_config" "$da_fp_driver" >>"$da_fp_list"
    fi
    if [ "$da_fp_rc" -eq 0 ]; then
      da__hash_paths "$da_fp_root" '' '' <"$da_fp_list" >>"$da_fp_tmp" || da_fp_rc=1
    fi
  else
    printf 'non-git\0' >>"$da_fp_tmp"
    da_fp_roots=${DA_NON_GIT_INPUT_ROOTS:-.agent}
    da_fp_roots="$da_fp_roots .agent"
    case "$da_fp_roots" in *$'\n'* | *$'\r'* | *$'\t'*) da_fp_rc=1 ;; esac
    if [ "$da_fp_rc" -eq 0 ]; then
      : >"$da_fp_list"
      da_fp_oldifs=$IFS; IFS=' '
      for da_fp_input in $da_fp_roots; do
        IFS=$da_fp_oldifs
        case "$da_fp_input" in '' | /* | *'/../'* | ../* | */.. | *'//'*) da_fp_rc=1; break ;; esac
        da_fp_probe=$da_fp_input
        da_fp_symlink_parent=0
        while [ "${da_fp_probe#*/}" != "$da_fp_probe" ]; do
          da_fp_probe=${da_fp_probe%/*}
          if [ -L "$da_fp_root/$da_fp_probe" ]; then da_fp_symlink_parent=1; break; fi
        done
        if [ "$da_fp_symlink_parent" -eq 1 ]; then
          printf '%s\n' "$da_fp_input" >>"$da_fp_list"
        elif [ -d "$da_fp_root/$da_fp_input" ] && [ ! -L "$da_fp_root/$da_fp_input" ]; then
          da_fp_nl=$'\n'; da_fp_cr=$'\r'; da_fp_tab=$'\t'
          if (cd "$da_fp_root" && find "./$da_fp_input" \( -name "*$da_fp_nl*" -o -name "*$da_fp_cr*" -o -name "*$da_fp_tab*" \) -print -quit) | grep -q .; then
            da_fp_rc=1; break
          fi
          (cd "$da_fp_root" && find "./$da_fp_input" \( -type f -o -type l \) -print) >>"$da_fp_list" || { da_fp_rc=1; break; }
        elif [ -e "$da_fp_root/$da_fp_input" ] || [ -L "$da_fp_root/$da_fp_input" ]; then
          printf '%s\n' "$da_fp_input" >>"$da_fp_list"
        else
          printf 'R\0%s\0missing\0' "$da_fp_input" >>"$da_fp_tmp"
        fi
        IFS=' '
      done
      IFS=$da_fp_oldifs
      for da_fp_required in "$da_fp_config" "$da_fp_driver"; do
        printf './%s\n' "$da_fp_required" >>"$da_fp_list"
      done
    fi
    if [ "$da_fp_rc" -eq 0 ]; then
      LC_ALL=C sort -u "$da_fp_list" -o "$da_fp_list" || da_fp_rc=1
    fi
    if [ "$da_fp_rc" -eq 0 ]; then
      da__hash_paths "$da_fp_root" $'\n' '' <"$da_fp_list" >>"$da_fp_tmp" || da_fp_rc=1
    fi
  fi
  if [ "$da_fp_rc" -eq 0 ]; then
    da_fp_digest=$(git hash-object --no-filters -- "$da_fp_tmp") || da_fp_rc=1
  fi
  rm -f "$da_fp_tmp" "$da_fp_list"
  [ -z "$da_fp_lines" ] || rm -f "$da_fp_lines" "$da_fp_lines.sub"
  [ "$da_fp_rc" -eq 0 ] || { echo "runtime.sh: could not fingerprint project inputs. Fix what the lines above name, or check that .agent/scripts/verify.conf and checks.sh exist, then run this call again" >&2; return 2; }
  printf '%s\n' "$da_fp_digest"
}

da_lock() {
  [ "$#" -eq 1 ] || { echo "runtime.sh: da_lock needs one argument" >&2; return 2; }
  da_lk_path=$1
  if (umask 077 && mkdir -- "$da_lk_path") 2>/dev/null; then
    printf '%s\n' "$$" >"$da_lk_path/owner" || { rmdir "$da_lk_path" 2>/dev/null; return 2; }
    return 0
  fi
  # Gone again: its holder released it between the mkdir and this check.
  if [ ! -e "$da_lk_path" ] && [ ! -L "$da_lk_path" ]; then
    echo "runtime.sh: lock was released while being taken: $da_lk_path. Run this call again" >&2; return 1
  fi
  [ -d "$da_lk_path" ] || { echo "runtime.sh: lock path is not a directory: $da_lk_path. If no node script is running, remove that path and run this call again" >&2; return 2; }
  # A writer that has made the lock directory but not yet recorded its pid
  # looks like this too, so it counts as held (1), which da_lock_wait retries.
  if [ ! -f "$da_lk_path/owner" ]; then
    echo "runtime.sh: lock has no demonstrable owner: $da_lk_path. A lock left with no owner for a whole wait is taken over. Run this call again" >&2; return 1
  fi
  da_lk_owner=$(cat "$da_lk_path/owner" 2>/dev/null) || {
    echo "runtime.sh: lock was released while being read: $da_lk_path. Run this call again" >&2; return 1
  }
  case "$da_lk_owner" in
    '') echo "runtime.sh: lock has no demonstrable owner: $da_lk_path. A lock left with no owner for a whole wait is taken over. Run this call again" >&2; return 1 ;;
    *[!0-9]*) echo "runtime.sh: lock has an invalid owner: $da_lk_path. If no node script is running, remove that directory and run this call again" >&2; return 2 ;;
  esac
  if da_lk_signal=$(LC_ALL=C kill -0 "$da_lk_owner" 2>&1); then
    echo "runtime.sh: lock is held by live pid $da_lk_owner: $da_lk_path. Another writer is running. Wait for it and run this call again" >&2; return 1
  fi
  case "$da_lk_signal" in
    *"No such process") ;;
    *"Operation not permitted"|*"Permission denied")
      echo "runtime.sh: lock owner pid $da_lk_owner exists but cannot be signalled: $da_lk_path. Another writer is running. Wait for it and run this call again" >&2; return 1 ;;
    *)
      echo "runtime.sh: cannot demonstrate that lock owner pid $da_lk_owner is dead: $da_lk_path. If no node script is running, remove that directory and run this call again" >&2; return 2 ;;
  esac
  # A holder that released the lock and exited also reads as dead, and another
  # writer may hold the lock by now: recover only a lock that still names the
  # dead pid.
  if [ "$(cat "$da_lk_path/owner" 2>/dev/null)" != "$da_lk_owner" ]; then
    echo "runtime.sh: lock changed hands while being checked: $da_lk_path. Run this call again" >&2; return 1
  fi
  rm -f -- "$da_lk_path/owner" 2>/dev/null && rmdir -- "$da_lk_path" 2>/dev/null || {
    echo "runtime.sh: could not recover dead lock: $da_lk_path. If no node script is running, remove that directory and run this call again" >&2; return 2;
  }
  if (umask 077 && mkdir -- "$da_lk_path") 2>/dev/null; then
    printf '%s\n' "$$" >"$da_lk_path/owner" || { rmdir "$da_lk_path" 2>/dev/null; return 2; }
    return 0
  fi
  echo "runtime.sh: lock was acquired concurrently: $da_lk_path. Another writer is running. Wait for it and run this call again" >&2
  return 1
}

# da_keep_replaced NODE KIND FILE: copy a record into the node's archive before
# a writer replaces or removes it, and print the copy's path from the project
# root. Git does not track every node, so this copy can be the only one left.
# The name carries the content version, so a retried call adds no second copy.
da_keep_replaced() {
  [ "$#" -eq 3 ] || { echo "runtime.sh: da_keep_replaced needs three arguments" >&2; return 2; }
  da_kr_dir="$1/archive/replaced/$2"
  da_kr_version=$(git hash-object --no-filters -- "$3") || return 1
  da_kr_name=${3##*/}
  da_kr_name="${da_kr_name%.md}.${da_kr_version:0:12}.md"
  mkdir -p "$da_kr_dir" || return 1
  if ! cp "$3" "$da_kr_dir/.$da_kr_name.$$" || ! mv -f "$da_kr_dir/.$da_kr_name.$$" "$da_kr_dir/$da_kr_name"; then
    rm -f "$da_kr_dir/.$da_kr_name.$$"
    return 1
  fi
  printf '.agent/archive/replaced/%s/%s\n' "$2" "$da_kr_name"
}

# da_lock, retried while a live writer holds the lock, for at most
# DA_LOCK_WAIT_SECONDS (default 10, a chosen default: a record writer holds its
# lock for one append or one file write, so parallel workers clear in well
# under a second, and a checkpoint that holds the log lock through its checks
# still ends in a refusal the caller sees). Other failures return at once.
#
# A writer records its pid right after it makes the lock directory, so a
# directory with no owner file at every attempt of a whole wait was left by a
# writer killed while releasing it, and no dead-owner check can clear it. The
# wait ends by removing it and taking the lock. rmdir removes only an empty
# directory, so a lock that gained an owner in the meantime stays held. A wait
# of 0 makes one attempt and never removes anything.
da_lock_wait() {
  [ "$#" -eq 1 ] || { echo "runtime.sh: da_lock_wait needs one argument" >&2; return 2; }
  da_lw_wait=${DA_LOCK_WAIT_SECONDS:-10}
  case "$da_lw_wait" in '' | *[!0-9]*) da_lw_wait=10 ;; esac
  # SECONDS is bash's own clock, so the wait needs no external command and a
  # project that puts its own date on PATH cannot disturb it.
  da_lw_end=$((SECONDS + da_lw_wait))
  da_lw_ownerless=1
  while :; do
    da_lw_err=$({ da_lock "$1" 2>&1 >&3; } 3>&1)
    da_lw_rc=$?
    if [ "$da_lw_rc" -ne 1 ] || [ ! -d "$1" ] || [ -e "$1/owner" ]; then da_lw_ownerless=0; fi
    [ "$da_lw_rc" -eq 1 ] && [ "$SECONDS" -lt "$da_lw_end" ] || break
    sleep 0.2
  done
  if [ "$da_lw_rc" -eq 1 ] && [ "$da_lw_ownerless" -eq 1 ] && [ "$da_lw_wait" -gt 0 ] \
    && rmdir -- "$1" 2>/dev/null; then
    da_lw_err=$({ da_lock "$1" 2>&1 >&3; } 3>&1)
    da_lw_rc=$?
    [ "$da_lw_rc" -ne 0 ] || echo "runtime.sh: took a lock left with no owner: $1" >&2
  fi
  [ -z "$da_lw_err" ] || printf '%s\n' "$da_lw_err" >&2
  return "$da_lw_rc"
}

da_unlock() {
  [ "$#" -eq 1 ] || { echo "runtime.sh: da_unlock needs one argument" >&2; return 2; }
  da_ul_path=$1
  [ -f "$da_ul_path/owner" ] || { echo "runtime.sh: lock has no owner: $da_ul_path" >&2; return 2; }
  da_ul_owner=$(cat "$da_ul_path/owner" 2>/dev/null) || return 2
  [ "$da_ul_owner" = "$$" ] || { echo "runtime.sh: refusing to release another process's lock: $da_ul_path" >&2; return 2; }
  rm -f -- "$da_ul_path/owner" && rmdir -- "$da_ul_path" || {
    echo "runtime.sh: could not release lock: $da_ul_path" >&2; return 2;
  }
}

# da_stem_awk prints an awk function, stem(word), that drops common English endings
# from a lowercase plain word, so "backups" finds "backup" and "retries" finds
# "retry". A word holding a digit or punctuation is an identifier, returned as
# it is. memory.sh lookup and docs.sh route both match words through it.
da_stem_awk() {
  # A here-document needs a writable temporary folder, which a read-only
  # sandbox lacks, and topic search must work there.
  printf '%s\n' '
  function stem(w,   b) {
    if (w !~ /^[a-z]+$/ || length(w) < 4) return w
    if (w ~ /ies$/ && length(w) > 4) w = substr(w, 1, length(w) - 3) "y"
    else if (w ~ /s$/ && w !~ /(ss|us|is)$/) w = substr(w, 1, length(w) - 1)
    if (w ~ /ied$/ && length(w) > 4) return substr(w, 1, length(w) - 3) "y"
    b = ""
    if (w ~ /ing$/) b = substr(w, 1, length(w) - 3)
    else if (w ~ /ed$/) b = substr(w, 1, length(w) - 2)
    # "noted" comes from "note", so a short remnant gets its e back. Without
    # it, "notes" would find every "not".
    if (b ~ /^[^aeiou][aeiouy][^aeiouwxy]$/) return b "e"
    if (length(b) >= 3 && b ~ /[aeiouy]/) {
      w = b
      if (length(w) > 3 && w ~ /(bb|dd|ff|gg|mm|nn|pp|rr|tt)$/) w = substr(w, 1, length(w) - 1)
    }
    if (length(w) > 4 && w ~ /e$/) w = substr(w, 1, length(w) - 1)
    return w
  }'
}

# da_doc_citations DOC: what a doc cites, one per line as its author spelled
# it: every Markdown link target, then every backticked span. HTML comments
# are skipped and fenced code is read. A link target loses its title and
# fragment, a span its :<line> suffix. links.sh's drift check and docs.sh
# route both read docs through it, so they agree on what a doc cites.
da_doc_citations() {
  [ "$#" -eq 1 ] || { echo "runtime.sh: da_doc_citations needs one argument" >&2; return 2; }
  awk '
    incm { if (/-->/) { incm = 0; sub(/.*-->/, "") } else next }
    { gsub(/<!--.*-->/, "") }
    /<!--/ { incm = 1; sub(/<!--.*/, "") }
    {
      s = $0
      while (match(s, /[]][(][^)]+[)]/)) {
        t = substr(s, RSTART + 2, RLENGTH - 3)
        s = substr(s, RSTART + RLENGTH)
        sub(/[[:space:]].*/, "", t)
        sub(/#.*/, "", t)
        link[++links] = t
      }
      s = $0
      while (match(s, /`[^`]+`/)) {
        t = substr(s, RSTART + 1, RLENGTH - 2)
        s = substr(s, RSTART + RLENGTH)
        sub(/:[0-9][0-9-]*$/, "", t)
        span[++spans] = t
      }
    }
    END {
      for (i = 1; i <= links; i++) print link[i]
      for (i = 1; i <= spans; i++) print span[i]
    }
  ' "$1"
}

# da_query_awk prints the awk functions topic search shares. parse_query reads
# QUERY from the environment into term[1..n], without filler and repeats.
# matches(i, text) says whether lowercase text holds term i.
da_query_awk() {
  da_stem_awk
  printf '%s\n' '
  function parse_query(   filler, raw, words, i, t, seen) {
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
  }
  function matches(i, text) {
    if (!index(text, term[i])) return base[i] != "" && index(text, base[i]) && text ~ ending[i]
    return !boundary[i] || text ~ boundary[i]
  }'
}

# da_project_docs ROOT QUERY: the sections of the project's own Markdown that
# answer QUERY best, as up to three "<path><TAB><line><TAB><heading>" lines and
# then "<TAB><count>" for the matches left out. It reads the tracked files of
# the checkout at ROOT, and prints nothing outside a Git work tree. Hidden,
# archive and vendored folders, changelogs and agent entry points are left out:
# they hold other people's, replaced or already loaded text. A section counts
# when it holds half of the query's words, and two of them if there are two.
# Three and one half are chosen defaults.
da_project_docs() {
  [ "$#" -eq 2 ] || { echo "runtime.sh: da_project_docs needs a root and a query" >&2; return 2; }
  local root lib needle
  local -a needles=()
  root=$(da_root "$1") || return 2
  lib=$(da_query_awk)
  while IFS= read -r needle; do
    needles+=(-e "$needle")
  done < <(QUERY="$2" awk "$lib"'BEGIN { parse_query(); for (i = 1; i <= n; i++) print (base[i] == "" ? term[i] : base[i]) }')
  [ "${#needles[@]}" -gt 0 ] || return 0
  # Git finds the candidate files, so only those are read line by line.
  git -C "$root" -c core.quotepath=false -c grep.fallbackToNoIndex=false grep --no-color --no-full-name --no-recurse-submodules \
    -lIiF "${needles[@]}" -- '*.md' 2>/dev/null | QUERY="$2" DA_ROOT="$root" awk "$lib"'
    function note(text, weight,   i) {
      text = tolower(text)
      together = 0
      for (i = 1; i <= n; i++) if (matches(i, text)) { together++; if (held[i] < weight) held[i] = weight }
      if (together > peak) peak = together
    }
    function close_section(   i, hits, score) {
      for (i = 1; i <= n; i++) {
        if (whole[i] > held[i]) held[i] = whole[i]
        if (held[i]) { hits++; score += held[i] }
        held[i] = 0
      }
      line_peak = peak
      peak = 0
      if (hits * 2 < n || (n > 1 && hits < 2)) return
      score += hits * 3 * n + line_peak * 2
      if (score > best) { best = score; at = start; label = heading }
    }
    BEGIN { parse_query() }
    /^"/ || seen[$0]++ { next }
    {
      low = tolower($0)
      if (low ~ /(^|\/)([.][^\/]*|archive|archives|node_modules|vendor|third_party)\//) next
      if (low ~ /(^|\/)(claude|agents|gemini|changelog|changes|history)[.]md$/) next
      file = $0
      path = ENVIRON["DA_ROOT"] "/" file
      best = row = 0
      start = 1
      heading = label = fence = ""
      for (i = 1; i <= n; i++) whole[i] = held[i] = 0
      note(file, 3)
      for (i = 1; i <= n; i++) { whole[i] = held[i]; held[i] = 0 }
      peak = 0
      while ((getline line < path) > 0) {
        row++
        if (fence == "" && line ~ /^#+ /) {
          close_section()
          start = row
          heading = line
          sub(/^#+ +/, "", heading)
          gsub(/[[:cntrl:]]/, " ", heading)
          note(line, 3)
          if (line ~ /^# /) for (i = 1; i <= n; i++) if (held[i]) whole[i] = 3
          continue
        }
        if (match(line, /^ *(```+|~~~+)/)) {
          mark = substr(line, 1, RLENGTH)
          sub(/^ */, "", mark)
          if (fence == "") fence = mark
          else if (index(mark, fence) == 1) fence = ""
        }
        note(line, 1)
      }
      close(path)
      close_section()
      if (!best) next
      found++
      for (k = 3; k >= 1 && best > top[k]; k--) {
        top[k + 1] = top[k]
        text[k + 1] = text[k]
      }
      top[k + 1] = best
      text[k + 1] = file "\t" at "\t" substr(label, 1, 160)
    }
    END {
      for (k = 1; k <= 3 && k <= found; k++) print text[k]
      if (found > 3) print "\t" found - 3
    }
  '
}
