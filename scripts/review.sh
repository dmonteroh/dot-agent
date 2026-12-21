#!/usr/bin/env bash

set -uo pipefail
unset CDPATH

VERSION=6.3.0
SOURCE_ROOTS=src
TEST_PATH_RE='(^|/)(([^/]+[._-])?(test|spec)s?|test[_-][^/]+|[^/]+(Test|Tests|Spec))\.(bash|c|cc|cjs|cpp|cs|cts|exs|go|java|js|jsx|kt|kts|lua|mjs|mts|php|py|rb|rs|scala|sh|swift|ts|tsx)$|\.bats$|(^|/)test/([^/]+/)*[^/]+\.(cjs|cts|js|mjs|mts|ts)$|(^|/)tests/([^/]+\.rs|[^/]+/main\.rs)$'
default_test_re=$TEST_PATH_RE
legacy_test_re='(^|/)(test|tests|spec|specs)/|(^|/)[^/]*(test|spec)\.[^/]+$'
CATALOGS=auto
MAX_FINDINGS=20
SCRATCH_DIR=tmp/scratch

usage() {
  cat <<'EOF'
Usage: review.sh [--base REF] [--root ROOT]
       review.sh --help | --version

Runs comments.sh once, then lists bounded, advisory candidates for new helper
catalog entries, test coverage, changed kept tests, and routed docs that cite
a changed path (docs.sh route). It also reports scratch files left in
SCRATCH_DIR. It does not stage files or claim that a catalog
match proves reuse or that a test name proves coverage.

Exit 0 means the review completed, 1 means comments.sh found blocking
comments, and 2 means the change could not be inspected.
EOF
}

selfdir=$(cd "$(dirname "$0")" && pwd)
root=.
base=""
base_given=0
while [ $# -gt 0 ]; do
  case "$1" in
  --base)
    [ $# -ge 2 ] || { echo "review.sh: --base needs a value" >&2; usage >&2; exit 2; }
    base=$2; base_given=1; shift 2 ;;
  --root)
    [ $# -ge 2 ] || { echo "review.sh: --root needs a value" >&2; usage >&2; exit 2; }
    root=$2; shift 2 ;;
  -h | --help) usage; exit 0 ;;
  --version) printf 'review.sh %s\n' "$VERSION"; exit 0 ;;
  *) echo "review.sh: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

conf="$selfdir/review.conf"
conf_get() { sed -n "s/^$1=//p" "$conf" 2>/dev/null | head -n 1; }
if [ -f "$conf" ]; then
  v=$(conf_get SOURCE_ROOTS); [ -n "$v" ] && SOURCE_ROOTS=$v
  v=$(conf_get TEST_PATH_RE); [ -n "$v" ] && TEST_PATH_RE=$v
  v=$(conf_get CATALOGS);     [ -n "$v" ] && CATALOGS=$v
  v=$(conf_get MAX_FINDINGS); [ -n "$v" ] && MAX_FINDINGS=$v
  # An empty SCRATCH_DIR is a value: it turns the scratch prompts off.
  grep -q '^SCRATCH_DIR=' "$conf" && SCRATCH_DIR=$(conf_get SCRATCH_DIR)
fi
case "$TEST_PATH_RE" in
  # A numeric backreference depends on the original capture group numbering.
  *\\[1-9]*) ;;
  "$legacy_test_re" | "$legacy_test_re|"*) TEST_PATH_RE=$default_test_re${TEST_PATH_RE#"$legacy_test_re"} ;;
esac

case "$MAX_FINDINGS" in
  "" | *[!0-9]*)
    echo "review.sh: MAX_FINDINGS must be a positive whole number: $MAX_FINDINGS" >&2
    exit 2 ;;
esac
if [ "$MAX_FINDINGS" -eq 0 ]; then
  echo "review.sh: MAX_FINDINGS must be greater than zero" >&2
  exit 2
fi
case "$SCRATCH_DIR" in
  /* | .. | ../* | */.. | */../*)
    echo "review.sh: SCRATCH_DIR must be a folder inside the project, not an absolute path or one with a .. part: $SCRATCH_DIR. Set a project-relative folder in review.conf, or leave the value empty to turn scratch prompts off" >&2
    exit 2 ;;
esac
SCRATCH_DIR=${SCRATCH_DIR%"${SCRATCH_DIR##*[!/]}"}
printf '' | grep -E "$TEST_PATH_RE" >/dev/null 2>&1
regex_rc=$?
if [ "$regex_rc" -gt 1 ]; then
  echo "review.sh: TEST_PATH_RE is not a valid regular expression: $TEST_PATH_RE" >&2
  exit 2
fi

root=$(cd "$root" 2>/dev/null && pwd -P) || {
  echo "review.sh: root is not a readable directory: $root" >&2
  exit 2
}
git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 || {
  echo "review.sh: root is not a Git worktree: $root" >&2
  exit 2
}
[ -x "$selfdir/comments.sh" ] || [ -f "$selfdir/comments.sh" ] || {
  echo "review.sh: comments.sh is missing beside review.sh" >&2
  exit 2
}

if [ "$base_given" -eq 0 ]; then
  comments_conf="$selfdir/comments.conf"
  configured_base=$(sed -n 's/^BASE_REF=//p' "$comments_conf" 2>/dev/null | head -n 1)
  base=${configured_base:-origin/main}
fi

if [ "$base_given" -eq 1 ]; then
  (cd "$root" && bash "$selfdir/comments.sh" "$base")
else
  (cd "$root" && bash "$selfdir/comments.sh")
fi
comments_rc=$?
case "$comments_rc" in
0 | 1) ;;
*) exit 2 ;;
esac

# Git's empty tree is the base of a first commit, and no commit is.
empty_tree=$(git -C "$root" hash-object -t tree /dev/null) || exit 2
if [ "$(git -C "$root" rev-parse --verify -q "$base")" = "$empty_tree" ]; then
  merge_base=$empty_tree
else
  merge_base=$(git -C "$root" merge-base "$base" HEAD 2>/dev/null) || {
    echo "review.sh: no merge base between '$base' and HEAD" >&2
    exit 2
  }
fi

tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/review-v63.XXXXXX") || {
  echo "review.sh: could not create temporary workspace" >&2
  exit 2
}
cleanup() { rm -rf "$tmpdir"; }
trap cleanup EXIT HUP INT TERM
git -C "$root" diff --relative --name-only --diff-filter=d -z "$merge_base" -- >"$tmpdir/tracked" || {
  echo "review.sh: git diff against '$merge_base' failed" >&2
  exit 2
}
git -C "$root" ls-files --others --exclude-standard -z >"$tmpdir/untracked" || {
  echo "review.sh: could not list untracked files" >&2
  exit 2
}

changed=()
sources=()
for origin in tracked untracked; do
  while IFS= read -r -d '' path; do
    [ -f "$root/$path" ] || continue
    if [ -n "$SCRATCH_DIR" ]; then
      case "$path" in "$SCRATCH_DIR"/*) continue ;; esac
    fi
    changed+=("$path")
    sources+=("$origin")
  done <"$tmpdir/$origin"
done

catalogs=()
if [ "$CATALOGS" = auto ]; then
  for catalog in "$root"/.agent/docs/*catalog*.md; do
    [ -f "$catalog" ] && catalogs+=("$catalog")
  done
else
  set -f
  for catalog in $CATALOGS; do
    case "$catalog" in /*) catalog_path=$catalog ;; *) catalog_path="$root/$catalog" ;; esac
    [ -f "$catalog_path" ] && catalogs+=("$catalog_path")
  done
  set +f
fi

is_test_path() {
  case "$1" in
    *.[mM][dD] | *.[mM][dD][xX] | *.[mM][aA][rR][kK][dD][oO][wW][nN]) return 1 ;;
  esac
  if [ "$TEST_PATH_RE" != "$default_test_re" ]; then
    printf '%s\n' "$1" | grep -Eq "$TEST_PATH_RE"
  else
    [[ "$1" =~ $TEST_PATH_RE ]]
  fi
}
is_source_path() {
  source_path=$1
  set -f
  for source_root in $SOURCE_ROOTS; do
    source_root=${source_root%/}
    case "$source_path" in "$source_root"/*) set +f; return 0 ;; esac
  done
  set +f
  return 1
}
supported_source() {
  case "$1" in
    *.js | *.jsx | *.mjs | *.cjs | *.ts | *.tsx | *.py | *.rb | *.go | *.sh | *.bash) return 0 ;;
    *) return 1 ;;
  esac
}

findings=0
findings_shown=0
emit_review() {
  findings=$((findings + 1))
  [ "$findings_shown" -lt "$MAX_FINDINGS" ] || return 0
  printf 'REVIEW: %s %s %s\n' "$1" "$2" "$3"
  findings_shown=$((findings_shown + 1))
}

tests=()
inspect=()
test_flags=()
: >"$tmpdir/paths"
: >"$tmpdir/map"
for i in "${!changed[@]}"; do
  path=${changed[$i]}
  test_file=0
  if is_test_path "$path"; then
    tests+=("$path")
    test_file=1
  else
    is_source_path "$path" || continue
  fi
  supported_source "$path" || continue
  if [ "$test_file" = 1 ]; then
    case "$path" in *.sh | *.bash) continue ;; esac
  fi
  inspect+=("$i")
  test_flags[$i]=$test_file
  added="$tmpdir/added.$i"
  if [ "${sources[$i]}" = untracked ]; then
    cp "$root/$path" "$added" || { echo "review.sh: could not inspect $path" >&2; exit 2; }
  elif [[ "$path" == *[[:cntrl:]]* || "$path" == *'"'* || "$path" == *'\'* ]]; then
    # C-quoted patch headers cannot be matched as literal pathnames.
    git -C "$root" --literal-pathspecs diff --no-color --unified=0 "$merge_base" -- "$path" \
      | awk '/^@@ / {hunk=1} hunk && /^\+/ {print substr($0, 2)}' >"$added" || exit 2
  else
    printf '%s\0' "$path" >>"$tmpdir/paths" || exit 2
    printf '%s\t%s\n' "$i" "$path" >>"$tmpdir/map" || exit 2
    : >"$added" || exit 2
  fi
done

if [ -s "$tmpdir/paths" ]; then
  # Only numbers from our path map can name output files. A line of added
  # source can itself start with "+++ b/", so read headers only before hunks.
  if ! xargs -0 git -C "$root" --literal-pathspecs -c core.quotepath=false diff --relative \
    --no-renames --no-color --src-prefix=a/ --dst-prefix=b/ --unified=0 "$merge_base" -- <"$tmpdir/paths" \
    | DIR="$tmpdir" awk '
      NR==FNR { ids[substr($0,index($0,"\t")+1)]=$1; next }
      /^diff --git / { if (out != "") close(out); out=""; hunk=0; next }
      !hunk && /^\+\+\+ b\// {
        name=substr($0,7)
        sub(/\t$/, "", name)
        if (!(name in ids)) exit 1
        out=ENVIRON["DIR"] "/added." ids[name]
        next
      }
      /^@@ / { hunk=1 }
      hunk && /^\+/ { if (out == "") exit 1; print substr($0,2) >>out }
    ' "$tmpdir/map" -; then
    echo "review.sh: could not attribute added lines to changed paths" >&2
    exit 2
  fi
fi

for i in ${inspect[@]+"${inspect[@]}"}; do
  path=${changed[$i]}
  test_file=${test_flags[$i]}
  added="$tmpdir/added.$i"
  symbols="$tmpdir/symbols"
  : >"$symbols"
  case "$path" in
  *.js | *.jsx | *.mjs | *.cjs | *.ts | *.tsx)
    sed -nE 's/^[[:space:]]*export[[:space:]]+(default[[:space:]]+)?(async[[:space:]]+)?function[[:space:]]+([A-Za-z_$][A-Za-z0-9_$]*).*/\3/p; s/^[[:space:]]*export[[:space:]]+(default[[:space:]]+)?class[[:space:]]+([A-Za-z_$][A-Za-z0-9_$]*).*/\2/p; s/^[[:space:]]*export[[:space:]]+(const|let|var)[[:space:]]+([A-Za-z_$][A-Za-z0-9_$]*)[[:space:]]*=.*/\2/p' "$added" >"$symbols" ;;
  *.py)
    sed -nE 's/^def[[:space:]]+([A-Za-z][A-Za-z0-9_]*)[[:space:]]*\(.*/\1/p' "$added" | grep -v '^_' >"$symbols" || true ;;
  *.rb)
    sed -nE 's/^[[:space:]]*def[[:space:]]+(self\.)?([A-Za-z][A-Za-z0-9_!?=]*).*/\2/p' "$added" >"$symbols" ;;
  *.go)
    sed -nE 's/^func[[:space:]]+(\([^)]*\)[[:space:]]+)?([A-Z][A-Za-z0-9_]*)[[:space:]]*\(.*/\2/p' "$added" >"$symbols" ;;
  *.sh | *.bash)
    sed -nE 's/^[[:space:]]*(function[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*(\(\))?[[:space:]]*\{[[:space:]]*$/\2/p' "$added" >"$symbols" ;;
  esac
  if [ "$test_file" -eq 1 ]; then
    # The test cases themselves are not helpers.
    grep -Ev '^(test|Test|Benchmark|Example|Fuzz|setup$|teardown$|setUp$|tearDown$)' "$symbols" >"$symbols.helpers" || true
    mv "$symbols.helpers" "$symbols"
  fi

  while IFS= read -r symbol; do
    [ -n "$symbol" ] || continue
    cataloged=0
    for catalog in "${catalogs[@]-}"; do
      [ -n "$catalog" ] || continue
      grep -Fq -- "$symbol" "$catalog" && { cataloged=1; break; }
    done
    if [ "$cataloged" -eq 0 ] && [ "$test_file" -eq 1 ]; then
      emit_review CATALOG_CANDIDATE "$path" "new test helper '$symbol' was not found textually in the configured catalogs; review whether a shared helper or fixture already does this, or a catalog entry belongs"
    elif [ "$cataloged" -eq 0 ]; then
      if [ "${#catalogs[@]}" -eq 0 ]; then
        emit_review CATALOG_CANDIDATE "$path" "new helper '$symbol'; no configured catalog is available to compare"
      else
        emit_review CATALOG_CANDIDATE "$path" "new helper '$symbol' was not found textually in the configured catalogs; review whether a catalog entry belongs"
      fi
    fi
  done <"$symbols"
  [ "$test_file" -eq 0 ] || continue

  source_name=${path##*/}
  source_stem=${source_name%.*}
  related_test=""
  for test_path in "${tests[@]-}"; do
    test_name=${test_path##*/}
    case "$test_name" in *"$source_stem"*) related_test=$test_path; break ;; esac
  done
  if [ -z "$related_test" ]; then
    if [ "${#tests[@]}" -eq 0 ]; then
      emit_review TEST_COVERAGE "$path" "no changed test file was detected; prove the change with a scratch test, or name the kept test that covers it"
    else
      emit_review TEST_COVERAGE "$path" "changed tests exist, but none has a filename containing '$source_stem'; review coverage rather than inferring it from names"
    fi
  fi
done

for path in "${tests[@]-}"; do
  [ -n "$path" ] || continue
  emit_review TEST_KEPT "$path" "a kept test changed; name the rule it protects that no kept test protects, or prove the change with a scratch test instead"
done

# A routed doc that cites a path this change touched may now describe the code
# wrongly, and the change is the moment to check it. docs.sh route answers it,
# so no session has to remember to ask. A doc the change also edited was read.
if [ -f "$selfdir/docs.sh" ] && [ -d "$root/.agent/docs" ]; then
  routes=$(bash "$selfdir/docs.sh" route "$root" --base "$merge_base" 2>/dev/null) || routes=""
  while IFS=$'\t' read -r doc cited; do
    [ -n "$doc" ] || continue
    edited=0
    for known in "${changed[@]-}"; do
      [ "$known" = ".agent/$doc" ] && { edited=1; break; }
    done
    [ "$edited" -eq 0 ] || continue
    emit_review DOC_ROUTE ".agent/$doc" "cites $cited, which this change touches; re-read it, and update it only where the change makes it wrong"
  done <<EOF
$(printf '%s\n' "$routes" | awk -F' [|] ' '
  /^ROUTE: / {
    d = substr($1, 8)
    if (d in paths) paths[d] = paths[d] ", " $NF
    else { order[++n] = d; paths[d] = $NF }
  }
  END { for (i = 1; i <= n; i++) print order[i] "\t" paths[order[i]] }
')
EOF
fi

if [ -n "$SCRATCH_DIR" ] && [ -d "$root/$SCRATCH_DIR" ]; then
  scratch_left=$(find "$root/$SCRATCH_DIR" -type f -print0 2>/dev/null | tr -dc '\000' | wc -c)
  scratch_left=$((scratch_left))
  [ "$scratch_left" -eq 0 ] \
    || printf 'REVIEW: SCRATCH_LEFT %s %d scratch file(s) remain; delete yours when the task ends\n' "$SCRATCH_DIR" "$scratch_left"
fi

if [ "$findings" -gt "$findings_shown" ]; then
  printf 'REVIEW: FINDINGS_TRUNCATED review.conf %d additional candidate(s) omitted by MAX_FINDINGS=%d\n' \
    "$((findings - findings_shown))" "$MAX_FINDINGS"
fi

exit "$comments_rc"
