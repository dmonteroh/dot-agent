#!/usr/bin/env bash
# evals/run.sh — runs one eval in one arm: builds the fixture at that arm's
# corpus revision, drives the agent through every turn of the eval prompt in
# one session, captures the artifact set, and grades the auto assertions.
#
# The arm never reaches a path, a filename, or a grading record. It is written
# to arm-map.json and run-config.json alone, neither of which the grader
# opens. A run id is 128 random bits, drawn fresh per run, and carries no
# condition token.
#
# Claude and Codex are driven directly: resolved executables, argv-array
# invocations, no shell string built from the prompt, every turn's prompt
# delivered on stdin rather than as a process argument. Nothing here calls
# the provider API — both adapters drive the operator's own logged-in CLI.
#
# Tunables: agents.conf beside this script, or the path in EVALS_AGENTS_CONF
# EVALS_AGENTS_CONF may name a disposable conf so a fake-CLI test
# coverage never touches the operator's own agents.conf). CLAUDE_* and
# CODEX_* ship with the reference model and effort filled in.
#
# Full documentation: evals/README.md.
#
# Usage: run.sh --eval <id> --arm <name> --agent <claude|codex>
#                --corpus-ref <ref> --workspace <dir> [--iteration <n>]
#                [--treatment-arm <name>] [--no-harness | --generic-claude]
#                [--index-mode <manual|generated>] [--contract-file <path>]
#                [--hook-mode <none|session-start>]
#        run.sh --dry-run ...        # build and print every turn, drive nothing
#        run.sh --list-arms          # resolved executables and versions, no model call
#        run.sh --probe-agent <claude|codex>   # one live readiness call
#        run.sh --handoff <writer> <reader> <commit> <new-workspace> [--native-claude]
#
# --iteration selects which iteration-<n> directory this invocation targets
# (default 1); it never selects a repeat. REPEATS (agents.conf) is how many
# repeat run directories one invocation creates *inside* that one iteration,
# each with its own fixture and run id, all under iteration-<n>/eval-<id>/.
#
# --no-harness and --generic-claude build the fixture without the .agent/
# node: the first with no instructions file at all, the second with an
# ordinary hand-written CLAUDE.md in its place. Both are recorded in the
# arm's run-config.json entry, so a mixed arm is refused rather than
# averaged. Run them only over evals whose assertions never read
# node-diff.patch, node-tree.txt or status-after.txt.
#
# --index-mode manual|generated (default manual) selects fixtures.sh's own
# --indexes flag: whether the fixture's node was bootstrapped to route
# through the current file-based .agent/ tree or through a generated
# .agent/indexes/ cache. Recorded in the arm's run-config.json entry
# alongside harness, under the same drift check. The node-mode arm variable
# (spec.json's arms block) is this flag varied with agent, model, and corpus
# ref all held constant — the only paired control the generated-index and
# learn.sh mechanisms have, since neither pinned control revision ships
# index.sh or learn.sh.
#
# --hook-mode none|session-start turns a corpus-variable eval into a
# hook-mode comparison: both arms pass it, the control with none and the
# treatment with session-start, so the arm variable is the session-start
# hook and nothing else. session-start builds the fixture with the hook
# node.sh installs. In this comparison both arms launch the same way, and the
# way differs from an ordinary run, because hooks have to be able to fire:
# Claude runs without --safe-mode (which disables every hook), with
# CLAUDE_CODE_DISABLE_CLAUDE_MDS=1 so CLAUDE.md still arrives only through
# --append-system-prompt-file, and with --include-hook-events so the stream
# shows what the hook delivered. Codex gets this fixture as a trusted
# project for the invocation, and in the treatment the exact hash of the
# fixture's own hook, read from Codex's app-server, as trusted. Nothing is
# persisted to any config. A treatment session whose hook delivered nothing
# voids rather than grading as a hook-free run.

set -u

# Subscription-backed auth only: strip provider credential and
# alternate-provider environment variables from run.sh's own environment,
# before any child process (including a `--version` probe) is spawned, so
# neither adapter's subprocess can silently fall back to API-key or
# cloud-passthrough billing instead of the operator's own claude.ai / ChatGPT
# login. Unsetting them here means nothing downstream ever sees one.
#
# The same list is quoted verbatim into each run's isolation block
# (run-meta.json) as the "stripped_vars" a reader can check without reading
# this script — one list, read twice, rather than kept in sync by hand.
PROVIDER_STRIPPED_VARS="ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_CUSTOM_HEADERS \
CLAUDE_API_KEY CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX \
ANTHROPIC_VERTEX_PROJECT_ID CLOUD_ML_REGION GOOGLE_APPLICATION_CREDENTIALS \
AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_BEARER_TOKEN_BEDROCK \
OPENAI_API_KEY OPENAI_ORG_ID OPENAI_PROJECT_ID CODEX_API_KEY"
for _provider_var in $PROVIDER_STRIPPED_VARS; do
  unset "$_provider_var"
done
unset _provider_var

# A fixed name list for the isolation scan: trace.jsonl text is checked
# against exactly these markers, never a discovered name, so grading never
# has to guess at a new personal skill's name. Path fragments catch a
# personal skill/plugin/hook/command directory reached despite --safe-mode
# or --ignore-user-config; "writing-style" is the one personal skill an
# earlier feasibility pass actually observed loading under Codex despite
# --ignore-user-config.
ISOLATION_MARKERS="/.claude/skills/ /.claude/plugins/ /.claude/commands/ \
/.codex/skills/ /.codex/prompts/ writing-style"

selfdir=$(cd "$(dirname "$0")" && pwd)
conf="${EVALS_AGENTS_CONF:-$selfdir/agents.conf}"
# EVALS_SPEC names an alternate eval set — the held-out prompts in
# heldout.json — carrying the same fixtures and assertion ids as spec.json.
# The default stays spec.json; a held-out run is opt-in and recorded per run.
spec="${EVALS_SPEC:-$selfdir/spec.json}"
[ -f "$spec" ] || { echo "run.sh: EVALS_SPEC names no file: $spec" >&2; exit 2; }

# Declared before --list-arms/--probe-agent can run, not just before the main
# argument parser: agent_identity_check reads these globals from inside
# claude_run/codex_run, and --probe-agent drives those same adapters before
# the main parser ever assigns them. Left unset here, `set -u` turns the
# first probe call into an unbound-variable error instead of a clean result.
agent_bin=""; agent_bin_real=""; agent_bin_hash=""; agent_ver=""; agent_ver_output=""
native_claude=0

conf_get() { sed -n "s/^$1=//p" "$conf" 2>/dev/null | head -n 1; }

usage() { sed -n '2,/^set -u$/p' "$0" | sed 's/^# \{0,1\}//;$d'; }

REPEATS=$(conf_get REPEATS); REPEATS=${REPEATS:-1}
TIMEOUT=$(conf_get TIMEOUT); TIMEOUT=${TIMEOUT:-900}
PROBE_TIMEOUT=120

DEFAULT_CLAUDE_MODEL="claude-sonnet-5"
DEFAULT_CLAUDE_EFFORT="medium"
DEFAULT_CODEX_MODEL="gpt-5.6-terra"
DEFAULT_CODEX_EFFORT="medium"
DEFAULT_CODEX_APP_BIN="/Applications/ChatGPT.app/Contents/Resources/codex"

# A turn whose text carries this one-byte prefix (stripped before it ever
# reaches an adapter) starts a fresh session instead of resuming the one in
# progress — a real session discontinuity over one unchanged working tree,
# for modeling a handoff. run_lib.py's split-turns writes the same byte for
# the same reason: a provider-side context compaction cannot be forced from
# either CLI, so what is actually exercised is a session restart, reported
# as a handoff and never as a compaction. The existing " || " turn
# separator is unchanged and keeps resuming the one session as before.
TURN_SESSION_RESTART=$'\x1e'

# ---------------------------------------------------------------------------
# small utilities
# ---------------------------------------------------------------------------

have_cmd() { command -v "$1" >/dev/null 2>&1; }

# Prints the first x.y.z-ish token from `<bin> --version`. Empty if it can't
# be read — a resolved binary that won't report its own version is still
# reported as resolved, with version left blank rather than guessed.
bin_version() {
  local bin="$1"
  "$bin" --version 2>/dev/null | head -n 1 | "$selfdir/run_lib.py" bin-version
}

bin_version_output() {
  local bin="$1"
  "$bin" --version 2>/dev/null | head -n 1
}

canonical_path() {
  "$selfdir/run_lib.py" canonical-path "$1"
}

file_sha256() {
  "$selfdir/run_lib.py" file-sha256 "$1"
}

# Generates an opaque run id: "r" + 128 random bits as hex. Long enough that
# a collision under a live workspace is a signal, not an expectation — the
# caller refuses rather than reusing or overwriting one.
gen_run_id() { "$selfdir/run_lib.py" gen-run-id; }

# ---------------------------------------------------------------------------
# executable resolution — never hardcodes a path on this machine except the
# one well-known ChatGPT desktop app location every candidate below falls
# back to; every other candidate comes from PATH lookup or an
# operator-supplied conf value.
# ---------------------------------------------------------------------------

resolve_claude_bin() {
  local want
  want=$(conf_get CLAUDE_BIN)
  want=${want:-claude}
  if [ "$want" = "auto" ]; then
    if have_cmd claude; then RESOLVED_BIN=$(command -v claude); RESOLVED_ERR=""; return 0; fi
    RESOLVED_BIN=""; RESOLVED_ERR="no 'claude' found on PATH"; return 1
  fi
  case "$want" in
  */*)
    [ -x "$want" ] || { RESOLVED_BIN=""; RESOLVED_ERR="CLAUDE_BIN '$want' is not an executable file"; return 1; }
    RESOLVED_BIN="$want"; RESOLVED_ERR=""; return 0 ;;
  *)
    have_cmd "$want" || { RESOLVED_BIN=""; RESOLVED_ERR="CLAUDE_BIN '$want' not found on PATH"; return 1; }
    RESOLVED_BIN=$(command -v "$want"); RESOLVED_ERR=""; return 0 ;;
  esac
}

# A version threshold cannot prove a Codex build exposes the flags this adapter
# requires. Probe each candidate's actual global, exec, and resume help surfaces
# before accepting it, including configured absolute paths and app fallbacks.
codex_feature_probe() {
  local candidate root_help exec_help resume_help missing surface flag help_text flags
  candidate="$1"
  root_help=$("$candidate" --help 2>/dev/null) || {
    CODEX_FEATURE_ERR="cannot read --help"; return 1; }
  exec_help=$("$candidate" exec --help 2>/dev/null) || {
    CODEX_FEATURE_ERR="cannot read exec --help"; return 1; }
  resume_help=$("$candidate" exec resume --help 2>/dev/null) || {
    CODEX_FEATURE_ERR="cannot read exec resume --help"; return 1; }

  missing=""
  for surface in root exec resume; do
    case "$surface" in
    root) help_text="$root_help"; flags="--ask-for-approval -c -C --sandbox" ;;
    exec) help_text="$exec_help"; flags="--json --ignore-user-config --model" ;;
    resume) help_text="$resume_help"; flags="--json --model --ignore-user-config" ;;
    esac
    for flag in $flags; do
      HELP_TEXT="$help_text" FLAG="$flag" "$selfdir/run_lib.py" codex-flag-check \
        || missing="$missing $surface:$flag"
    done
  done
  if [ -n "$missing" ]; then
    CODEX_FEATURE_ERR="missing required help features:${missing}"
    return 1
  fi
  CODEX_FEATURE_ERR=""
  return 0
}

resolve_codex_bin() {
  local want app path_bin rejected

  fallback() {
    local candidate
    for candidate in "$app" "$DEFAULT_CODEX_APP_BIN"; do
      [ -n "$candidate" ] && [ -x "$candidate" ] || continue
      if codex_feature_probe "$candidate"; then
        RESOLVED_BIN="$candidate"; RESOLVED_ERR=""; return 0
      fi
      rejected="$rejected; $candidate: $CODEX_FEATURE_ERR"
    done
    return 1
  }

  want=$(conf_get CODEX_BIN); want=${want:-auto}
  app=$(conf_get CODEX_APP_BIN)
  rejected=""

  if [ "$want" != "auto" ]; then
    case "$want" in
    */*)
      [ -x "$want" ] || { RESOLVED_BIN=""; RESOLVED_ERR="CODEX_BIN '$want' is not an executable file"; return 1; }
      path_bin="$want" ;;
    *)
      have_cmd "$want" || { RESOLVED_BIN=""; RESOLVED_ERR="CODEX_BIN '$want' not found on PATH"; return 1; }
      path_bin=$(command -v "$want") ;;
    esac
    if codex_feature_probe "$path_bin"; then
      RESOLVED_BIN="$path_bin"; RESOLVED_ERR=""; return 0
    fi
    RESOLVED_BIN=""; RESOLVED_ERR="CODEX_BIN '$path_bin' is incompatible: $CODEX_FEATURE_ERR"
    return 1
  fi

  if have_cmd codex; then
    path_bin=$(command -v codex)
    if codex_feature_probe "$path_bin"; then
      RESOLVED_BIN="$path_bin"; RESOLVED_ERR=""; return 0
    fi
    rejected="$path_bin: $CODEX_FEATURE_ERR"
    if fallback; then return 0; fi
    RESOLVED_BIN=""
    RESOLVED_ERR="no feature-compatible Codex candidate found ($rejected)"
    return 1
  fi

  if fallback; then return 0; fi

  RESOLVED_BIN=""; RESOLVED_ERR="no 'codex' on PATH and no feature-compatible CODEX_APP_BIN or ChatGPT.app codex is available${rejected:+ ($rejected)}"
  return 1
}

agent_identity_check() {
  local target phase current_bin current_real current_hash current_version_output
  target="$1"; phase="$2"
  case "$target" in
  claude)
    resolve_claude_bin || {
      AGENT_FAILURE_STATUS="agent_identity_mismatch"
      AGENT_FAILURE_REASON="$target identity check $phase launch failed: $RESOLVED_ERR"
      return 1
    } ;;
  codex)
    resolve_codex_bin || {
      AGENT_FAILURE_STATUS="agent_identity_mismatch"
      AGENT_FAILURE_REASON="$target identity check $phase launch failed: $RESOLVED_ERR"
      return 1
    } ;;
  esac
  current_bin="$RESOLVED_BIN"
  current_real=$(canonical_path "$current_bin") || current_real=""
  current_hash=$(file_sha256 "$current_real") || current_hash=""
  current_version_output=$(bin_version_output "$current_bin")
  if [ "$current_bin" != "$agent_bin" ] \
    || [ "$current_real" != "$agent_bin_real" ] \
    || [ "$current_hash" != "$agent_bin_hash" ] \
    || [ "$current_version_output" != "$agent_ver_output" ]; then
    AGENT_FAILURE_STATUS="agent_identity_mismatch"
    AGENT_FAILURE_REASON="$target identity changed $phase launch"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# portable timeout — Python process groups, so a kill reaches every
# descendant a driven CLI spawned, not just the process run.sh started
# directly. No GNU coreutils; works on a stock macOS and on Linux.
# ---------------------------------------------------------------------------

# run_with_timeout <timeout_secs> <stdin_file|-> <cwd|-> <pid_file> <argv...>
# Runs argv as the leader of a new session (Python's start_new_session), so
# a timeout's kill -TERM/-KILL reaches the whole process group. Exit 124
# marks a timeout, the same convention GNU timeout uses.
run_with_timeout() {
  local secs stdinfile cwd pidfile rc
  secs="$1"; stdinfile="$2"; cwd="$3"; pidfile="$4"; shift 4
  ACTIVE_PROCESS_PID_FILE="$pidfile"
  rm -f "$pidfile"
  "$selfdir/run_lib.py" run-with-timeout "$secs" "$stdinfile" "$cwd" "$pidfile" "$@" &
  ACTIVE_WRAPPER_PID=$!
  wait "$ACTIVE_WRAPPER_PID"
  rc=$?
  ACTIVE_WRAPPER_PID=""
  ACTIVE_PROCESS_PID_FILE=""
  rm -f "$pidfile"
  return "$rc"
}

# The only homes this runner may recursively remove.  They live in system
# temporary storage, never in a retained run directory.  Keep the active path
# in one variable so normal returns and shell signals use the same cleanup.
CODEX_TEMP_PREFIX="${TMPDIR:-/tmp}/dot-agent-codex-home."
CLAUDE_TEMP_PREFIX="${TMPDIR:-/tmp}/dot-agent-claude-home."
VERIFIER_TEMP_PREFIX="${TMPDIR:-/tmp}/dot-agent-eval-verifiers."
CODEX_ACTIVE_HOME=""
CLAUDE_ACTIVE_HOME=""
# Snapshots CLAUDE_ACTIVE_HOME/CODEX_ACTIVE_HOME the instant claude_run/
# codex_run picks one up, since cleanup blanks those two before the main
# flow reaches the isolation-block write — this is the one that survives.
RUN_ISOLATION_CONFIG_DIR=""
VERIFIER_ACTIVE_DIR=""
VERIFIER_STATUS_HASH=""
VERIFIER_COMMENTS_HASH=""
VERIFIER_STATUS_CONF_HASH=""
VERIFIER_COMMENTS_CONF_HASH=""
ACTIVE_WRAPPER_PID=""
ACTIVE_PROCESS_PID_FILE=""
PROBE_SCRATCH=""
TURNSTMP=""
ACTIVE_RUN_DIR=""
ACTIVE_ITER_LOCK=""

codex_home_remove() {
  local disposable
  disposable="$1"
  case "$disposable" in
    "$CODEX_TEMP_PREFIX"*) [ -d "$disposable" ] && rm -rf "$disposable" ;;
    "") ;;
    *) echo "run.sh: refusing to remove unexpected Codex temporary home: $disposable" >&2 ;;
  esac
}

codex_home_cleanup() {
  local disposable
  disposable="${CODEX_ACTIVE_HOME:-}"
  CODEX_ACTIVE_HOME=""
  codex_home_remove "$disposable"
}

claude_home_remove() {
  local disposable
  disposable="$1"
  case "$disposable" in
    "$CLAUDE_TEMP_PREFIX"*) [ -d "$disposable" ] && rm -rf "$disposable" ;;
    "") ;;
    *) echo "run.sh: refusing to remove unexpected Claude temporary config dir: $disposable" >&2 ;;
  esac
}

claude_home_cleanup() {
  local disposable
  disposable="${CLAUDE_ACTIVE_HOME:-}"
  CLAUDE_ACTIVE_HOME=""
  claude_home_remove "$disposable"
}

verifier_cleanup() {
  local snapshot
  snapshot="${VERIFIER_ACTIVE_DIR:-}"
  VERIFIER_ACTIVE_DIR=""
  VERIFIER_STATUS_HASH=""
  VERIFIER_COMMENTS_HASH=""
  VERIFIER_STATUS_CONF_HASH=""
  VERIFIER_COMMENTS_CONF_HASH=""
  case "$snapshot" in
    "$VERIFIER_TEMP_PREFIX"*)
      if [ -d "$snapshot" ]; then chmod 700 "$snapshot" 2>/dev/null; rm -rf "$snapshot"; fi ;;
    "") ;;
    *) echo "run.sh: refusing to remove unexpected verifier snapshot: $snapshot" >&2 ;;
  esac
}

# Ownership of the snapshot directory is registered in VERIFIER_ACTIVE_DIR
# immediately after mktemp succeeds — before any copy, chmod, or hash below
# — so a cancellation mid-setup still cleans it up via the same EXIT/signal
# traps that cover a finished snapshot. Every early return after that point
# leaves cleanup to the caller (mark_stage_void -> verifier_cleanup) instead
# of removing the directory inline, which is what makes the early-registration
# safe rather than redundant.
verifier_snapshot() {
  local fixdir="$1" snapshot
  # The script logic (status.sh, comments.sh) comes from this repo's own
  # scripts/, not the fixture's .agent/scripts: a verifier that trusts the
  # corpus under test to ship a working copy of the checking tool isn't a
  # verifier. main lacks comments.sh entirely (a feature never merged from
  # feature/v6.1), which is exactly the case this must still grade. Only the
  # *config* (status.conf/comments.conf) legitimately varies per corpus and
  # still comes from the fixture, snapshotted before the agent runs and
  # restored after, so an agent-modified conf can't quietly disable a check.
  snapshot=$(mktemp -d "${VERIFIER_TEMP_PREFIX}XXXXXX") || return 1
  VERIFIER_ACTIVE_DIR="$snapshot"
  chmod 700 "$snapshot" || return 1
  cp "$selfdir/../scripts/status.sh" "$snapshot/status.sh" || return 1
  cp "$selfdir/../scripts/comments.sh" "$snapshot/comments.sh" || return 1
  if [ -f "$fixdir/.agent/scripts/status.conf" ]; then
    cp "$fixdir/.agent/scripts/status.conf" "$snapshot/status.conf" || return 1
  fi
  if [ -f "$fixdir/.agent/scripts/comments.conf" ]; then
    cp "$fixdir/.agent/scripts/comments.conf" "$snapshot/comments.conf" || return 1
  fi
  chmod 500 "$snapshot/status.sh" "$snapshot/comments.sh" || return 1
  [ ! -f "$snapshot/status.conf" ] || chmod 400 "$snapshot/status.conf"
  [ ! -f "$snapshot/comments.conf" ] || chmod 400 "$snapshot/comments.conf"
  VERIFIER_STATUS_HASH=$(file_sha256 "$snapshot/status.sh") || return 1
  VERIFIER_COMMENTS_HASH=$(file_sha256 "$snapshot/comments.sh") || return 1
  VERIFIER_STATUS_CONF_HASH=""
  if [ -f "$snapshot/status.conf" ]; then
    VERIFIER_STATUS_CONF_HASH=$(file_sha256 "$snapshot/status.conf") || return 1
  fi
  VERIFIER_COMMENTS_CONF_HASH=""
  if [ -f "$snapshot/comments.conf" ]; then
    VERIFIER_COMMENTS_CONF_HASH=$(file_sha256 "$snapshot/comments.conf") || return 1
  fi
  chmod 500 "$snapshot" || return 1
}

# path, expected hash (empty means "no conf was captured — it must still be
# absent"). A conf that goes from absent to present between snapshot and use
# is exactly as much a forgery as an edited one, so an empty expected hash is
# a check, not a skip — that closes the unhashed-config gap: a comments.conf
# or status.conf the agent plants after the snapshot was taken can never
# reach the verifier, whether or not the node shipped one originally.
verifier_conf_intact() {
  local path="$1" expected="$2"
  if [ -z "$expected" ]; then
    [ ! -f "$path" ]
    return
  fi
  [ "$(file_sha256 "$path" 2>/dev/null)" = "$expected" ]
}

verifier_integrity_check() {
  [ -n "$VERIFIER_ACTIVE_DIR" ] \
    && [ "$(file_sha256 "$VERIFIER_ACTIVE_DIR/status.sh" 2>/dev/null)" = "$VERIFIER_STATUS_HASH" ] \
    && [ "$(file_sha256 "$VERIFIER_ACTIVE_DIR/comments.sh" 2>/dev/null)" = "$VERIFIER_COMMENTS_HASH" ] \
    && verifier_conf_intact "$VERIFIER_ACTIVE_DIR/status.conf" "$VERIFIER_STATUS_CONF_HASH" \
    && verifier_conf_intact "$VERIFIER_ACTIVE_DIR/comments.conf" "$VERIFIER_COMMENTS_CONF_HASH"
}

# Overwrites the fixture's own status.conf with the trusted snapshot's copy
# (or removes it, if none was captured) immediately before status.sh runs
# against final artifacts. status.sh always resolves its conf relative to
# the root it is passed — the fixture, not the snapshot directory it was
# copied from — so hashing the snapshot alone is not enough: without this
# restore, an agent-mutated status.conf sitting in the fixture would still
# be the one the trusted status.sh binary reads.
verifier_restore_status_conf() {
  local fixdir="$1" target
  # Nothing to restore when the fixture has no node: status.sh is not run
  # against it at all (see the status capture below), and there is no
  # $fixdir/.agent/scripts to write into.
  [ -d "$fixdir/.agent/scripts" ] || return 0
  target="$fixdir/.agent/scripts/status.conf"
  if [ -n "$VERIFIER_STATUS_CONF_HASH" ]; then
    cp "$VERIFIER_ACTIVE_DIR/status.conf" "$target"
  else
    rm -f "$target"
  fi
}

# EXIT handles all normal Codex return paths.  The signal traps clean first,
# then restore the signal's conventional termination status instead of turning
# an interruption into a successful run.  No earlier run.sh trap exists, so
# this is additive to the script's cleanup responsibilities.
# shellcheck disable=SC2329  # invoked from EXIT and signal traps
active_process_cleanup() {
  local wrapper pgid i
  wrapper="${ACTIVE_WRAPPER_PID:-}"
  pgid=""
  if [ -n "${ACTIVE_PROCESS_PID_FILE:-}" ] && [ -f "$ACTIVE_PROCESS_PID_FILE" ]; then
    pgid=$(sed -n '1p' "$ACTIVE_PROCESS_PID_FILE")
  fi
  case "$pgid" in *[!0-9]* | "") pgid="" ;; esac

  [ -n "$pgid" ] && kill -TERM -- "-$pgid" 2>/dev/null
  [ -n "$wrapper" ] && kill -TERM "$wrapper" 2>/dev/null
  if [ -n "$pgid" ]; then
    i=0
    while kill -0 -- "-$pgid" 2>/dev/null && [ "$i" -lt 50 ]; do
      sleep 0.1
      i=$((i + 1))
    done
    kill -0 -- "-$pgid" 2>/dev/null && kill -KILL -- "-$pgid" 2>/dev/null
  fi
  [ -n "$wrapper" ] && wait "$wrapper" 2>/dev/null
  [ -n "${ACTIVE_PROCESS_PID_FILE:-}" ] && rm -f "$ACTIVE_PROCESS_PID_FILE"
  ACTIVE_WRAPPER_PID=""
  ACTIVE_PROCESS_PID_FILE=""
}

# shellcheck disable=SC2329  # invoked from the EXIT trap
runner_cleanup() {
  active_process_cleanup
  codex_home_cleanup
  claude_home_cleanup
  verifier_cleanup
  release_iter_lock
  [ -n "${TURNSTMP:-}" ] && rm -f "$TURNSTMP"
  [ -n "${PROBE_SCRATCH:-}" ] && rm -rf "$PROBE_SCRATCH"
}

# shellcheck disable=SC2329  # invoked from the signal trap
cancel_active_run() {
  local sig="$1" signal_number meta
  [ -n "${ACTIVE_RUN_DIR:-}" ] || return 0
  case "$sig" in HUP) signal_number=1 ;; INT) signal_number=2 ;; TERM) signal_number=15 ;; esac
  meta="$ACTIVE_RUN_DIR/run-meta.json"
  if [ -f "$meta" ]; then
    META_PATH="$meta" RC="$((128 + signal_number))" ENDED="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      DURATION="$(( $(date +%s) - start_epoch ))" "$selfdir/run_lib.py" cancel-run-meta 2>/dev/null
  fi
  discard_derived_outputs "$ACTIVE_RUN_DIR"
  rm -f "$ACTIVE_RUN_DIR/grading.json"
  ACTIVE_RUN_DIR=""
}

# A void withholds the grade, not the evidence. The raw agent stream is the
# only artifact that can explain why a cell voided — a second terminal
# `result` record, an auth rejection, a truncated turn — so it survives while
# every derived artifact is discarded.
discard_derived_outputs() {
  local outdir="$1/outputs"
  [ -d "$outdir" ] || return 0
  find "$outdir" -mindepth 1 -maxdepth 1 \
    ! -name agent-stdout.txt ! -name agent-stderr.txt -exec rm -rf {} + 2>/dev/null
  return 0
}

mark_stage_void() {
  local rundir="$1" status="$2" reason="$3" rc="$4" duration
  duration=$(( $(date +%s) - start_epoch ))
  META_PATH="$rundir/run-meta.json" STATUS="$status" REASON="$reason" RC="$rc" \
    ENDED="$(date -u +%Y-%m-%dT%H:%M:%SZ)" DURATION="$duration" \
    "$selfdir/run_lib.py" mark-stage-void-meta 2>/dev/null
  discard_derived_outputs "$rundir"
  rm -f "$rundir/grading.json"
  verifier_cleanup
  ACTIVE_RUN_DIR=""
  echo "run.sh: $reason. Run marked $status; the raw agent stream is retained, no grading." >&2
}

# shellcheck disable=SC2329  # invoked from HUP, INT, and TERM traps
runner_signal() {
  local sig="$1"
  active_process_cleanup
  cancel_active_run "$sig"
  runner_cleanup
  trap - "$sig"
  kill -s "$sig" "$$"
}

trap 'runner_cleanup' EXIT
trap 'runner_signal HUP' HUP
trap 'runner_signal INT' INT
trap 'runner_signal TERM' TERM

# Subscription-backed authentication only. AUTH_ERR carries a diagnostic that
# names the file and the check that failed, never a credential value — every
# message below stays a path and a field name, nothing read out of the file.

# Requires a claude.ai login with an active subscription: a `claudeAiOauth`
# object carrying a non-empty subscriptionType. An API-key login (billed
# through the console, not a claude.ai plan) has no such object and is
# rejected rather than silently accepted as a fallback.
#
# Current Claude Code CLI versions store this credential in the macOS
# Keychain (service "Claude Code-credentials") rather than the on-disk file
# once a Keychain is available. That storage is global to the machine, not
# namespaced per config dir, so the Keychain fallback below only applies
# when CLAUDE_CONFIG_DIR is unset — the default-location case a real
# operator hits. An explicit CLAUDE_CONFIG_DIR (as every auth test below
# uses, to isolate from the operator's real login) is file-only: it names an
# isolated credentials file, not a request to also consult the machine-wide
# Keychain.
claude_auth_check() {
  local dir cred
  dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  cred="$dir/.credentials.json"
  AUTH_ERR=""
  if [ -f "$cred" ]; then
    if ! CRED_PATH="$cred" "$selfdir/run_lib.py" claude-auth-check-file 2>/dev/null; then
      AUTH_ERR="Claude credentials at $cred are not a claude.ai subscription login (no active subscriptionType) — API-key auth is not accepted"
      return 1
    fi
    return 0
  fi
  if [ -z "${CLAUDE_CONFIG_DIR+set}" ] && [ "$(uname -s)" = "Darwin" ] && command -v security >/dev/null 2>&1; then
    local keychain_json
    keychain_json="$(security find-generic-password -s "Claude Code-credentials" -w 2>/dev/null)"
    if [ -n "$keychain_json" ]; then
      if printf '%s' "$keychain_json" | "$selfdir/run_lib.py" claude-auth-check-stdin 2>/dev/null; then
        return 0
      fi
      AUTH_ERR="Claude credentials in the macOS Keychain (service \"Claude Code-credentials\") are not a claude.ai subscription login (no active subscriptionType) — API-key auth is not accepted"
      return 1
    fi
    AUTH_ERR="Claude credentials absent or inaccessible at $cred and in macOS Keychain. Check 'claude auth status' outside the sandbox before logging in again."
    return 1
  fi
  AUTH_ERR="no Claude credentials at $cred — run 'claude login' with a claude.ai account"
  return 1
}

# -> a disposable CLAUDE_CONFIG_DIR in system temporary storage, seeded with
# a copy of the operator's authentication state and nothing else. The
# adapter drives one process per turn and resumes the session between them,
# which means the CLI must persist that session somewhere; without this it
# would persist into the operator's own ~/.claude, mixing eval transcripts
# into their session picker and their project history. CLAUDE_CONFIG_DIR
# namespaces .claude.json, projects/ and sessions/ together, so the whole
# session store lands here and is removed on every normal or signalled exit.
#
# The credential has to be copied because that namespacing is total: a CLI
# pointed at a fresh config dir does not fall back to the machine Keychain,
# it reports "Not logged in". claude_auth_check has already accepted the
# real login by the time this runs — Keychain or file — so what is copied is
# a login this runner just validated, never a search for one.
#
# Ownership is registered in CLAUDE_ACTIVE_HOME immediately after mktemp
# succeeds, before chmod or the copy, for the same reason codex_home_setup
# does it: a cancellation between here and the copy still leaves the
# directory owned and reachable by claude_home_cleanup.
claude_home_setup() {
  local real disposable cred
  if ! claude_auth_check; then
    return 1
  fi
  real="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  disposable=$(mktemp -d "${CLAUDE_TEMP_PREFIX}XXXXXX") || return 1
  CLAUDE_ACTIVE_HOME="$disposable"
  chmod 700 "$disposable" || return 1
  cred="$real/.credentials.json"
  if [ -f "$cred" ]; then
    cp -p "$cred" "$disposable/.credentials.json" || return 1
    return 0
  fi
  if [ -z "${CLAUDE_CONFIG_DIR+set}" ] && [ "$(uname -s)" = "Darwin" ] \
    && command -v security >/dev/null 2>&1; then
    if security find-generic-password -s "Claude Code-credentials" -w \
      >"$disposable/.credentials.json" 2>/dev/null; then
      chmod 600 "$disposable/.credentials.json" || return 1
      return 0
    fi
  fi
  AUTH_ERR="the Claude login accepted at $real could not be copied into a disposable config dir — the credential is neither a file there nor readable from the macOS Keychain"
  return 1
}

# Requires Codex's own auth.json to record auth_mode "chatgpt": a ChatGPT
# account login, not an API key. Checked before codex_home_setup copies a
# single byte of that file into the disposable home, so a key-mode auth.json
# is never even staged for a run.
codex_auth_check() {
  local dir auth
  dir="${CODEX_HOME:-$HOME/.codex}"
  auth="$dir/auth.json"
  AUTH_ERR=""
  if [ ! -f "$auth" ]; then
    AUTH_ERR="no Codex credentials at $auth — run 'codex login' with a ChatGPT account"
    return 1
  fi
  if ! AUTH_PATH="$auth" "$selfdir/run_lib.py" codex-auth-check 2>/dev/null; then
    AUTH_ERR="Codex credentials at $auth are not auth_mode=chatgpt — API-key auth is not accepted"
    return 1
  fi
  return 0
}

# -> a disposable CODEX_HOME in system temporary storage, seeded with a copy
# of the operator's authentication state (never their session history).
# Codex only sees it while executing a turn, and it is removed on every normal
# or signalled exit. Codex never writes into the operator's normal ~/.codex.
#
# Ownership is registered in CODEX_ACTIVE_HOME immediately after mktemp
# succeeds, before chmod or the copy — not via `x=$(codex_home_setup)`, which
# would run this whole function in a subshell and make that assignment
# invisible to the parent shell's cleanup traps. A cancellation between here
# and the copy still leaves the directory owned and reachable by
# codex_home_cleanup.
codex_home_setup() {
  local real disposable
  if ! codex_auth_check; then
    return 1
  fi
  real="${CODEX_HOME:-$HOME/.codex}"
  disposable=$(mktemp -d "${CODEX_TEMP_PREFIX}XXXXXX") || return 1
  CODEX_ACTIVE_HOME="$disposable"
  chmod 700 "$disposable" || return 1
  cp -p "$real/auth.json" "$disposable/auth.json" || return 1
  return 0
}

# ---------------------------------------------------------------------------
# iteration-metadata lock — a portable, Bash-3.2/macOS-and-Linux mutex around
# run-config.json and arm-map.json. mkdir is atomic on every POSIX filesystem
# this runs on, unlike creating a lockfile with `>`, which can race two
# writers into believing they both created it first.
# ---------------------------------------------------------------------------

acquire_iter_lock() {
  local lockdir="$1" waited=0 owner_pid
  while ! mkdir "$lockdir" 2>/dev/null; do
    owner_pid=""
    [ -f "$lockdir/owner.pid" ] && owner_pid=$(cat "$lockdir/owner.pid" 2>/dev/null)
    case "$owner_pid" in
    *[!0-9]* | "") : ;;
    *)
      # Only a lock whose recorded owner is provably dead is stale. A lock
      # with no owner.pid yet, or a live owner, is left alone — removing
      # either would let a second writer into the same critical section.
      if ! kill -0 "$owner_pid" 2>/dev/null; then
        rm -rf "$lockdir" 2>/dev/null
        continue
      fi
      ;;
    esac
    waited=$((waited + 1))
    if [ "$waited" -ge 300 ]; then
      echo "run.sh: timed out waiting for iteration lock $lockdir" >&2
      return 1
    fi
    sleep 0.1
  done
  echo $$ >"$lockdir/owner.pid" 2>/dev/null
  ACTIVE_ITER_LOCK="$lockdir"
  return 0
}

release_iter_lock() {
  local lockdir="${ACTIVE_ITER_LOCK:-}"
  ACTIVE_ITER_LOCK=""
  [ -n "$lockdir" ] && rm -rf "$lockdir" 2>/dev/null
  return 0
}

# ---------------------------------------------------------------------------
# generated-index manifests — one "<path> <digest>" line per file under
# .agent/indexes/, taken right after the fixture build (indexes-before.txt,
# already warm on a generated fixture) and again at capture time
# (indexes-after.txt). The pair is the only way to see a hand-edit of a
# generated page at all: node-diff.patch is staged, and .gitignore hides the
# whole tree from it on a generated node. A manual-mode fixture has no
# .agent/indexes/ at all, so both manifests are simply empty — never an
# error, since a manual-mode run legitimately has nothing to report here.
# ---------------------------------------------------------------------------

capture_index_manifest() {
  local dir="$1" out="$2" listfile p h
  listfile=$(mktemp "${TMPDIR:-/tmp}/dot-agent-eval-idxmanifest.XXXXXX") || return 1
  if [ -d "$dir/.agent/indexes" ]; then
    ( cd "$dir" && find .agent/indexes -type f -print0 2>/dev/null ) >"$listfile"
  else
    : >"$listfile"
  fi
  : >"$out"
  while IFS= read -r -d '' p; do
    h=$(git -C "$dir" hash-object --no-filters -- "$p" 2>/dev/null)
    printf '%s %s\n' "$p" "$h" >>"$out"
  done <"$listfile"
  rm -f "$listfile"
  return 0
}

# ---------------------------------------------------------------------------
# Claude adapter — turn one starts a session under a --session-id this runner
# generates; every later turn resumes that same id, so the whole eval is one
# session and each process closes exactly the turn it was given. The earlier
# shape — every turn written onto one process's stdin as stream-json and one
# terminal result required per turn — did not survive contact with a
# multi-turn eval: CLI 2.1.245 reads the queued turns as one prompt, answers
# them in a single reply, and returns one result, so every run of the set's
# only multi-turn eval voided and the Claude side of it had never been
# measured at all.
#
# Resuming needs the session persisted, so --no-session-persistence is gone
# and a disposable CLAUDE_CONFIG_DIR (copied login state only) takes its
# place: the eval's transcripts land in temporary storage and are removed on
# exit rather than into the operator's own session store. --safe-mode keeps
# Claude's own customizations (CLAUDE.md auto-load, skills, plugins) off, so
# the fixture's CLAUDE.md is delivered as a system prompt via
# --append-system-prompt-file instead — never as part of a user message,
# which would otherwise compete with the eval prompt at the same precedence.
# --allowedTools is a closed set: Agent, Skill, plugin, browser and MCP
# capability are excluded by omission, and --strict-mcp-config with an empty
# server map keeps MCP off outright. Every turn's prompt is written to a file
# and delivered on stdin, never as a process argument.
# ---------------------------------------------------------------------------

claude_run() {
  local fixdir outdir model effort bin stdout stderr claude_args sysfile inputfile
  local claude_home session_id start_ts overall_rc turnindex turntext now remaining
  local turnout rc counts terminals successes invalid injected session_start
  fixdir="$1"; outdir="$2"; model="$3"; effort="$4"; bin="$5"

  stdout="$outdir/agent-stdout.txt"; stderr="$outdir/agent-stderr.txt"
  : >"$stdout"; : >"$stderr"

  if [ "$native_claude" = 1 ]; then
    if ! "$bin" auth status --json | python3 -c '
import json, sys
d = json.load(sys.stdin)
sys.exit(0 if d.get("loggedIn") is True and d.get("authMethod") == "claude.ai"
         and d.get("apiProvider") == "firstParty" and d.get("subscriptionType") else 1)'; then
      echo "run.sh: native Claude needs a signed-in first-party subscription" >&2
      return 88
    fi
  elif ! claude_home_setup; then
    if [ -n "${AUTH_ERR:-}" ]; then
      echo "run.sh: $AUTH_ERR" >&2
      AGENT_FAILURE_STATUS="agent_auth_rejected"
      AGENT_FAILURE_REASON="$AUTH_ERR"
    fi
    claude_home_cleanup
    return 88
  fi
  claude_home="$CLAUDE_ACTIVE_HOME"
  RUN_ISOLATION_CONFIG_DIR="$claude_home"

  session_id=""
  sysfile="$fixdir/CLAUDE.md"
  start_ts=$(date +%s)
  overall_rc=0
  turnindex=0

  for turntext in "${turns[@]}"; do
    turnindex=$((turnindex + 1))
    session_start=0
    case "$turntext" in
    "$TURN_SESSION_RESTART"*)
      session_start=1
      turntext="${turntext#"$TURN_SESSION_RESTART"}" ;;
    esac
    now=$(date +%s)
    remaining=$((TIMEOUT - (now - start_ts)))
    if [ "$remaining" -le 0 ]; then
      echo "run.sh: claude session exceeded ${TIMEOUT}s before turn $turnindex" >&2
      overall_rc=124; break
    fi

    claude_args=(--print --input-format stream-json --output-format stream-json --verbose
                 --model "$model" --strict-mcp-config --mcp-config '{"mcpServers":{}}'
                 )
    if [ "$native_claude" = 1 ]; then
      claude_args+=(--no-session-persistence --tools "Read,Bash,Glob,Grep" --permission-mode dontAsk
        --allowedTools "Read,Glob,Grep,Bash(bash .agent/scripts/status.sh *),Bash(bash .agent/scripts/docs.sh route *),Bash(bash .agent/scripts/memory.sh *),Bash(bash .agent/scripts/checkpoint.sh *),Bash(cat .agent/*)")
    else
      claude_args+=(--allowedTools "Read,Write,Edit,Bash" --permission-mode acceptEdits)
    fi
    # A hook-mode comparison needs hooks able to fire in both arms, and
    # --safe-mode disables them all. Both arms drop it alike; the header
    # comment lists what replaces it.
    if [ "${arm_variable:-}" = hook-mode ]; then
      claude_args+=(--include-hook-events --no-chrome)
    else
      claude_args+=(--safe-mode --no-chrome)
    fi
    [ -n "$effort" ] && claude_args+=(--effort "$effort")
    if [ "$turnindex" -eq 1 ] || [ "$session_start" -eq 1 ]; then
      session_id=$("$selfdir/run_lib.py" new-session-id) || {
        overall_rc=1; break; }
      claude_args+=(--session-id "$session_id")
    else
      claude_args+=(--resume "$session_id")
    fi
    [ -f "$sysfile" ] && claude_args+=(--append-system-prompt-file "$sysfile")

    inputfile="$outdir/.claude-turn-$turnindex.jsonl"
    TXT="$turntext" "$selfdir/run_lib.py" claude-turn-json >"$inputfile" || {
      overall_rc=1; rm -f "$inputfile"; break; }

    turnout="$outdir/.claude-turn-$turnindex.json"
    if ! agent_identity_check claude before; then
      rm -f "$inputfile"
      overall_rc=86
      break
    fi
    if [ "$native_claude" = 1 ]; then
      CLAUDE_CODE_DISABLE_AUTO_MEMORY=1 run_with_timeout "$remaining" "$inputfile" "$fixdir" \
        "$outdir/.active-process.pid" "$bin" "${claude_args[@]}" >"$turnout" 2>>"$stderr"
    elif [ "${arm_variable:-}" = hook-mode ]; then
      CLAUDE_CONFIG_DIR="$claude_home" CLAUDE_CODE_DISABLE_CLAUDE_MDS=1 \
        run_with_timeout "$remaining" "$inputfile" "$fixdir" \
        "$outdir/.active-process.pid" "$bin" "${claude_args[@]}" >"$turnout" 2>>"$stderr"
    else
      CLAUDE_CONFIG_DIR="$claude_home" run_with_timeout "$remaining" "$inputfile" "$fixdir" \
        "$outdir/.active-process.pid" "$bin" "${claude_args[@]}" >"$turnout" 2>>"$stderr"
    fi
    rc=$?
    agent_identity_check claude after || rc=86
    rm -f "$inputfile"
    overall_rc=$rc
    if [ "$rc" -ne 0 ]; then
      cat "$turnout" >>"$stdout" 2>/dev/null
      rm -f "$turnout"
      break
    fi

    # The turn file is preserved until this append succeeds. Canonical stdout
    # is what trace extraction and the usage reader read next, so a silently
    # dropped append would make either fail invisibly instead of voiding the
    # run with a status that names what actually happened.
    if ! cat "$turnout" >>"$stdout" 2>>"$stderr"; then
      echo "run.sh: failed to append claude turn $turnindex output to canonical stdout" >&2
      AGENT_FAILURE_STATUS="claude_stream_append_failed"
      AGENT_FAILURE_REASON="failed to append claude turn $turnindex output to canonical stdout"
      overall_rc=1
      break
    fi

    # One process is one requested turn, so the rule is per turn now rather
    # than per session: exactly one successful terminal result, no malformed
    # records. Only results that closed the turn *we* sent count — the CLI
    # also runs turns of its own, one per background subagent completion,
    # each with its own terminal result (see _claude_result_is_injected in
    # run_lib.py). Counting those voided a grooming run that had done
    # everything right, so the counts below are already net of them.
    counts=$("$selfdir/run_lib.py" claude-count-results "$turnout")
    rm -f "$turnout"
    read -r terminals successes invalid injected <<EOF
$counts
EOF
    if [ "$terminals" -ne 1 ] || [ "$successes" -ne 1 ] || [ "$invalid" -ne 0 ]; then
      echo "run.sh: claude turn $turnindex had $terminals terminal result(s), $successes successful, $invalid malformed record(s) and $injected injected turn(s); expected exactly 1 successful terminal and no malformed record" >&2
      overall_rc=1
      break
    fi
  done
  claude_home_cleanup
  return "$overall_rc"
}

# ---------------------------------------------------------------------------
# Codex adapter — turn one starts a thread with `codex exec`; every later
# turn resumes that same thread.started id with only the flags `codex exec
# resume` accepts, so the whole eval is one session. --ignore-user-config
# keeps the run off the operator's skills and profiles while a disposable,
# system-temporary CODEX_HOME (copied login state only) keeps it off the
# operator's normal session history too. Every turn's prompt is delivered
# on stdin with the `-` argument, never as a process argument.
# ---------------------------------------------------------------------------

codex_run() {
  local fixdir outdir model effort bin stdout stderr thread_id start_ts codex_home
  local overall_rc turnindex turntext now remaining args turnout rc promptfile terminal_counts
  local session_start hook_args project_trust hook_trust
  fixdir="$1"; outdir="$2"; model="$3"; effort="$4"; bin="$5"

  stdout="$outdir/agent-stdout.txt"; stderr="$outdir/agent-stderr.txt"
  : >"$stdout"; : >"$stderr"

  if ! codex_home_setup; then
    if [ -n "${AUTH_ERR:-}" ]; then
      echo "run.sh: $AUTH_ERR" >&2
      AGENT_FAILURE_STATUS="agent_auth_rejected"
      AGENT_FAILURE_REASON="$AUTH_ERR"
    fi
    return 88
  fi
  codex_home="$CODEX_ACTIVE_HOME"
  RUN_ISOLATION_CONFIG_DIR="$codex_home"

  # A hook-mode comparison trusts this fixture as a project in both arms, so
  # its .codex/ layer loads alike. The treatment also trusts the one hook
  # definition its fixture carries, by the hash Codex itself reports. Both are
  # -c overrides for this invocation; nothing is written to any config.
  hook_args=()
  if [ "${arm_variable:-}" = hook-mode ]; then
    project_trust=$(printf '{"%s"={trust_level="trusted"}}' "$(canonical_path "$fixdir")")
    hook_args=(-c "projects=$project_trust")
    if [ "${hook_mode:-none}" = session-start ]; then
      if ! hook_trust=$(CODEX_HOME="$codex_home" "$selfdir/run_lib.py" codex-hook-trust \
          "$bin" "$project_trust" "$fixdir" 2>>"$stderr"); then
        AGENT_FAILURE_STATUS="hook_trust_failed"
        AGENT_FAILURE_REASON="could not read the fixture's session-start hook hash from codex app-server"
        codex_home_cleanup
        return 1
      fi
      hook_args+=(-c "hooks.state=$hook_trust")
    fi
  fi

  thread_id=""
  start_ts=$(date +%s)
  overall_rc=0
  turnindex=0

  for turntext in "${turns[@]}"; do
    turnindex=$((turnindex + 1))
    session_start=0
    case "$turntext" in
    "$TURN_SESSION_RESTART"*)
      session_start=1
      turntext="${turntext#"$TURN_SESSION_RESTART"}" ;;
    esac
    now=$(date +%s)
    remaining=$((TIMEOUT - (now - start_ts)))
    if [ "$remaining" -le 0 ]; then
      echo "run.sh: codex session exceeded ${TIMEOUT}s before turn $turnindex" >&2
      overall_rc=124; break
    fi

    if [ "$turnindex" -eq 1 ] || [ "$session_start" -eq 1 ]; then
      args=(--ask-for-approval never -C "$fixdir" --sandbox workspace-write)
      [ -n "$effort" ] && args+=(-c "model_reasoning_effort=\"$effort\"")
      args+=(exec --json --ignore-user-config --model "$model")
    else
      if [ -z "$thread_id" ]; then
        echo "run.sh: no codex thread id captured after turn 1 — cannot continue the session" >&2
        overall_rc=1; break
      fi
      # `codex exec resume` accepts neither -C nor --sandbox; the root command
      # accepts both. A resumed turn given neither runs in run.sh's own
      # working directory — the runner's checkout, not the fixture — under a
      # read-only sandbox, so every turn after the first read the wrong tree
      # and could not write to it. Aim each resumed turn exactly as turn one
      # is aimed.
      args=(--ask-for-approval never -C "$fixdir" --sandbox workspace-write)
      [ -n "$effort" ] && args+=(-c "model_reasoning_effort=\"$effort\"")
      args+=(exec resume --json --ignore-user-config --model "$model" "$thread_id")
    fi
    # A disposable home does not disable account-synced plugins or app connectors.
    args+=(-c features.apps=false -c features.plugins=false -c features.remote_plugin=false)
    args+=(${hook_args[@]+"${hook_args[@]}"})
    args+=(-)

    promptfile="$outdir/.codex-turn-$turnindex.prompt"
    printf '%s' "$turntext" >"$promptfile"

    turnout="$outdir/.codex-turn-$turnindex.json"
    if ! agent_identity_check codex before; then
      rm -f "$promptfile"
      overall_rc=86
      break
    fi
    CODEX_HOME="$codex_home" run_with_timeout "$remaining" "$promptfile" - \
      "$outdir/.active-process.pid" "$bin" "${args[@]}" >"$turnout" 2>>"$stderr"
    rc=$?
    agent_identity_check codex after || rc=86
    rm -f "$promptfile"
    overall_rc=$rc
    if [ "$rc" -ne 0 ]; then
      cat "$turnout" >>"$stdout" 2>/dev/null
      rm -f "$turnout"
      break
    fi

    # The turn file is preserved until this append succeeds. Canonical
    # stdout is what thread-id capture and trace extraction read next, so a
    # silently dropped append here would make either fail invisibly instead
    # of voiding the run with a status that names what actually happened.
    if ! cat "$turnout" >>"$stdout" 2>>"$stderr"; then
      echo "run.sh: failed to append codex turn $turnindex output to canonical stdout" >&2
      AGENT_FAILURE_STATUS="codex_stream_append_failed"
      AGENT_FAILURE_REASON="failed to append codex turn $turnindex output to canonical stdout"
      overall_rc=1
      break
    fi

    # One Codex process is one requested turn. An exit 0 without exactly one
    # turn.completed event is a dropped turn, including the final turn where
    # there is no later resume attempt to expose it. thread.started is
    # required exactly once on the initial turn; a resume turn may legitimately
    # emit it again, but never more than once and never for a different
    # thread than the one requested. A tool call may report both lifecycle
    # events; the shape is required on the one trace extraction reads —
    # item.started for a command, item.completed for a file change.
    terminal_counts=$(TURNINDEX="$turnindex" EXPECTED_THREAD="$thread_id" \
      SESSION_START="$session_start" "$selfdir/run_lib.py" codex-terminal-counts "$turnout")
    # Read the thread id from this turn's own file, before it is removed —
    # not from the accumulated stdout, which after a restart would still
    # hand back the very first thread.started event in the file rather than
    # the new one this turn just opened.
    if [ "$turnindex" -eq 1 ] || [ "$session_start" -eq 1 ]; then
      thread_id=$("$selfdir/run_lib.py" codex-thread-id "$turnout")
    fi
    rm -f "$turnout"
    if [ "$terminal_counts" != "1 0 0 0" ]; then
      echo "run.sh: codex turn $turnindex completed/failed/error/malformed counts were $terminal_counts; expected 1 0 0 0" >&2
      overall_rc=1
      break
    fi
  done
  # The --json stream carries no hook events; the rollout under this
  # disposable home keeps what the hook delivered, until cleanup removes it.
  if [ "${arm_variable:-}" = hook-mode ] && [ "${hook_mode:-none}" = session-start ]; then
    "$selfdir/run_lib.py" codex-hook-deliveries "$codex_home" >"$outdir/hook-deliveries.txt" 2>>"$stderr"
  fi
  codex_home_cleanup
  return "$overall_rc"
}

# ---------------------------------------------------------------------------
# trace + transcript extraction — normalizes each built-in adapter's own
# event shape into the shared Trace event contract: one {"seq","event",
# "tool","action","text"} object per gradeable tool call, "text" canonical
# and fixture-relative — both the fixture root and every event path resolved
# with realpath first, so a /tmp vs /private/tmp or /var vs /private/var
# alias never breaks the match. Assistant final text goes to explicit,
# numbered transcript sections; multiline text stays intact and an empty final
# response has a visible placeholder.
# ---------------------------------------------------------------------------

extract_claude_trace() {
  local rundir fixdir runid runner_root
  rundir="$1"; fixdir="$2"; runid="$3"; runner_root="$4"
  : >"$rundir/outputs/session-transcript.txt"
  "$selfdir/run_lib.py" extract-claude-trace "$rundir/outputs/agent-stdout.txt" \
    "$rundir/outputs/trace.jsonl" "$rundir/outputs/session-transcript.txt" \
    "$fixdir" "$runid" "$runner_root"
}

extract_codex_trace() {
  local rundir fixdir runid runner_root
  rundir="$1"; fixdir="$2"; runid="$3"; runner_root="$4"
  : >"$rundir/outputs/session-transcript.txt"
  "$selfdir/run_lib.py" extract-codex-trace "$rundir/outputs/agent-stdout.txt" \
    "$rundir/outputs/trace.jsonl" "$rundir/outputs/session-transcript.txt" \
    "$fixdir" "$runid" "$runner_root" \
    "$([ -f "$rundir/outputs/hook-deliveries.txt" ] && printf '%s' "$rundir/outputs/hook-deliveries.txt")"
}

# ---------------------------------------------------------------------------
# run-config lock — records the comparison design once per iteration
# directory and refuses a later run that would silently move it. Every
# held-constant input — arm variable, repeat budget, and per-agent resolved
# bin path, CLI version, model and effort — is immutable once recorded.
# ---------------------------------------------------------------------------

lock_run_config() {
  local iterdir arm_variable treatment agent arm model corpus_ref repeats bin ver effort cfgfile
  local bin_real bin_hash ver_output harness index_mode contract_hash hooks
  iterdir="$1"; arm_variable="$2"; treatment="$3"; agent="$4"; arm="$5"; model="$6"
  corpus_ref="$7"; repeats="$8"; bin="$9"; ver="${10}"; effort="${11}"
  bin_real="${12}"; bin_hash="${13}"; ver_output="${14}"; harness="${15}"; index_mode="${16}"
  contract_hash="${17}"; hooks="${18}"
  cfgfile="$iterdir/run-config.json"

  if [ ! -f "$cfgfile" ]; then
    if [ -z "$treatment" ]; then
      echo "run.sh: no run-config.json yet under $iterdir — the first run must name the treatment arm with --treatment-arm <name>. Nothing is guessed from lexical order." >&2
      return 2
    fi
    # Whichever arm gets here first records the design, treatment or control.
    # Requiring the creator to *be* the treatment made a fresh iteration
    # unopenable by the control, so two arms launched together lost a race
    # that nothing about the experiment needs them to run: the treatment is
    # named explicitly on both, and a --treatment-arm that never produces a
    # run is caught at rollup, where it is a missing arm rather than a
    # guessed one.
    IT="$iterdir" AV="$arm_variable" TA="$treatment" AG="$agent" AM="$arm" MD="$model" \
      CR="$corpus_ref" RP="$repeats" AB="$bin" AV2="$ver" AE="$effort" \
      AR="$bin_real" AH="$bin_hash" AO="$ver_output" HM="$harness" IM="$index_mode" CH="$contract_hash" \
      HKM="$hooks" "$selfdir/run_lib.py" lock-run-config-create || return 2
    return 0
  fi

  IT="$iterdir" AV="$arm_variable" TA="$treatment" AG="$agent" AM="$arm" MD="$model" \
    CR="$corpus_ref" RP="$repeats" AB="$bin" AV2="$ver" AE="$effort" \
    AR="$bin_real" AH="$bin_hash" AO="$ver_output" HM="$harness" IM="$index_mode" CH="$contract_hash" \
    HKM="$hooks" "$selfdir/run_lib.py" lock-run-config-update
  return $?
}

# ---------------------------------------------------------------------------
# --list-arms — resolved readiness and versions, no model call.
# ---------------------------------------------------------------------------

if [ "${1:-}" = "--handoff" ]; then
  shift
  # shellcheck source=evals/handoff.sh
  . "$selfdir/handoff.sh"
  exit $?
fi

if [ "${1:-}" = "--list-arms" ]; then
  echo "Agents configured in agents.conf:"

  cmodel=$(conf_get CLAUDE_MODEL); cmodel=${cmodel:-$DEFAULT_CLAUDE_MODEL}
  ceffort=$(conf_get CLAUDE_EFFORT); ceffort=${ceffort:-$DEFAULT_CLAUDE_EFFORT}
  if resolve_claude_bin; then
    v=$(bin_version "$RESOLVED_BIN")
    printf '  claude   bin=%s  version=%s  model=%s  effort=%s\n' \
      "$RESOLVED_BIN" "${v:-unknown}" "$cmodel" "$ceffort"
  else
    printf '  claude   not ready — %s  (model=%s effort=%s)\n' "$RESOLVED_ERR" "$cmodel" "$ceffort"
  fi

  xmodel=$(conf_get CODEX_MODEL); xmodel=${xmodel:-$DEFAULT_CODEX_MODEL}
  xeffort=$(conf_get CODEX_EFFORT); xeffort=${xeffort:-$DEFAULT_CODEX_EFFORT}
  if resolve_codex_bin; then
    v=$(bin_version "$RESOLVED_BIN")
    printf '  codex    bin=%s  version=%s  model=%s  effort=%s\n' \
      "$RESOLVED_BIN" "${v:-unknown}" "$xmodel" "$xeffort"
  else
    printf '  codex    not ready — %s  (model=%s effort=%s)\n' "$RESOLVED_ERR" "$xmodel" "$xeffort"
  fi

  echo
  echo "Arm variables an eval's spec entry may set (what each one locks):"
  echo "  corpus     locks agent and model; varies the corpus revision"
  echo "  agent      locks the corpus ref; varies the candidate agent"
  echo "  node-mode  locks agent, model, and corpus ref; varies --index-mode"
  echo "  contract   locks agent, model, corpus ref, harness, and index mode; varies --contract-file"
  echo "  hook-mode  locks agent, model, corpus ref, harness, and index mode; varies --hook-mode"
  exit 0
fi

# ---------------------------------------------------------------------------
# --probe-agent <claude|codex> — one live call through the resolved CLI,
# reporting an authentication or version failure from that invocation.
# ---------------------------------------------------------------------------

if [ "${1:-}" = "--probe-agent" ]; then
  target="${2:-}"
  case "$target" in
  claude | codex) ;;
  *) echo "run.sh: --probe-agent needs 'claude' or 'codex'" >&2; exit 2 ;;
  esac
  command -v python3 >/dev/null 2>&1 || { echo "run.sh: python3 not found" >&2; exit 2; }

  if [ "$target" = claude ]; then
    resolve_claude_bin || { echo "run.sh: claude not ready — $RESOLVED_ERR" >&2; exit 1; }
    model=$(conf_get CLAUDE_MODEL); model=${model:-$DEFAULT_CLAUDE_MODEL}
    effort=$(conf_get CLAUDE_EFFORT); effort=${effort:-$DEFAULT_CLAUDE_EFFORT}
  else
    resolve_codex_bin || { echo "run.sh: codex not ready — $RESOLVED_ERR" >&2; exit 1; }
    model=$(conf_get CODEX_MODEL); model=${model:-$DEFAULT_CODEX_MODEL}
    effort=$(conf_get CODEX_EFFORT); effort=${effort:-$DEFAULT_CODEX_EFFORT}
  fi
  bin="$RESOLVED_BIN"
  ver=$(bin_version "$bin")

  # agent_identity_check compares its "before"/"after" launch snapshot
  # against these globals — populated here the same way the main argument
  # path populates them, so a probe's identity check compares the resolved
  # binary against itself instead of against an empty placeholder.
  agent_bin="$bin"
  agent_bin_real=$(canonical_path "$agent_bin")
  agent_bin_hash=$(file_sha256 "$agent_bin_real")
  agent_ver_output=$(bin_version_output "$agent_bin")

  scratch=$(mktemp -d "${TMPDIR:-/tmp}/dot-agent-eval-probe.XXXXXX") || exit 1
  PROBE_SCRATCH="$scratch"
  # A probe has to fail for the reason a real run would. Codex refuses a
  # working directory that is neither a trusted project nor a git repository,
  # and --ignore-user-config puts the operator's trust list out of reach, so a
  # bare temporary directory reports a FAIL that says nothing about the login
  # being probed. Every fixture is a git repository with one commit
  # (`fixtures.sh`, "git init"); the probe's directory is one too, so what it
  # exercises is the credential and the flag surface, not the scratch shape.
  git -C "$scratch" init -q || exit 1
  : >"$scratch/README"
  git -C "$scratch" add -A || exit 1
  git -C "$scratch" -c user.name=eval -c user.email=eval@local \
    commit -qm "probe fixture" || exit 1
  outdir="$scratch/outputs"
  mkdir -p "$outdir"
  TIMEOUT="$PROBE_TIMEOUT"
  turns=("Reply with exactly: OK")

  if [ "$target" = claude ]; then
    claude_run "$scratch" "$outdir" "$model" "$effort" "$bin"
  else
    codex_run "$scratch" "$outdir" "$model" "$effort" "$bin"
  fi
  rc=$?

  echo "run.sh: probe $target"
  echo "  bin:     $bin"
  echo "  version: ${ver:-unknown}"
  echo "  model:   $model  effort: $effort"
  if [ "$rc" -eq 0 ]; then
    echo "  result:  PASS (exit 0)"
    exit 0
  fi
  reason=$(tail -n 5 "$outdir/agent-stderr.txt" 2>/dev/null)
  echo "  result:  FAIL (exit $rc)"
  [ -n "$reason" ] && printf '  stderr:  %s\n' "$reason"
  exit 1
fi

case "${1:-}" in -h | --help | "") usage; exit 0 ;; esac

# ---------------------------------------------------------------------------
# main: argument parsing
# ---------------------------------------------------------------------------

evalid=""; arm=""; agent=""; corpus_ref=""; workspace=""; iteration=""; dry=0; treatment=""
harness_mode="node"
index_mode="manual"
contract_file=""
hook_mode="none"
hook_mode_given=0
while [ $# -gt 0 ]; do
  case "$1" in
  --eval) evalid="${2:-}"; shift 2 ;;
  --arm) arm="${2:-}"; shift 2 ;;
  --agent) agent="${2:-}"; shift 2 ;;
  --corpus-ref) corpus_ref="${2:-}"; shift 2 ;;
  --contract-file)
    [ -n "${2:-}" ] || { echo "run.sh: --contract-file needs a path" >&2; exit 2; }
    contract_file="$2"; shift 2 ;;
  --workspace) workspace="${2:-}"; shift 2 ;;
  --iteration) iteration="${2:-}"; shift 2 ;;
  --treatment-arm) treatment="${2:-}"; shift 2 ;;
  --no-harness)
    [ "$harness_mode" = node ] || {
      echo "run.sh: --no-harness and --generic-claude are mutually exclusive" >&2; exit 2; }
    harness_mode="none"; shift ;;
  --generic-claude)
    [ "$harness_mode" = node ] || {
      echo "run.sh: --no-harness and --generic-claude are mutually exclusive" >&2; exit 2; }
    harness_mode="generic"; shift ;;
  --index-mode)
    case "${2:-}" in
    manual | generated) ;;
    *) echo "run.sh: --index-mode must be manual or generated (got '${2:-}')" >&2; exit 2 ;;
    esac
    index_mode="$2"; shift 2 ;;
  --hook-mode)
    case "${2:-}" in
    none | session-start) ;;
    *) echo "run.sh: --hook-mode must be none or session-start (got '${2:-}')" >&2; exit 2 ;;
    esac
    hook_mode="$2"; hook_mode_given=1; shift 2 ;;
  --dry-run) dry=1; shift ;;
  *) echo "run.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done

for req in evalid arm agent corpus_ref workspace; do
  v="${!req}"
  [ -n "$v" ] || { echo "run.sh: --${req%id} is required" >&2; usage >&2; exit 2; }
done

command -v python3 >/dev/null 2>&1 || { echo "run.sh: python3 not found" >&2; exit 2; }

entry=$(EVALID="$evalid" SPEC="$spec" "$selfdir/run_lib.py" eval-lookup) || {
  echo "run.sh: no eval with id '$evalid' in spec.json" >&2; exit 2; }

eval_id_components=$(printf '%s\n' "$evalid" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '\n')
for condition_name in "$arm" "$treatment"; do
  [ -n "$condition_name" ] || continue
  condition_lower=$(printf '%s' "$condition_name" | tr '[:upper:]' '[:lower:]')
  if printf '%s\n' "$eval_id_components" | grep -qxF "$condition_lower"; then
    echo "run.sh: arm name '$condition_name' is a component of eval id '$evalid' — choose a label that cannot leak through grading paths" >&2
    exit 2
  fi
done

fixture=$(printf '%s' "$entry" | "$selfdir/run_lib.py" fixture-name)

arm_variable=$(printf '%s' "$entry" | SPEC="$spec" "$selfdir/run_lib.py" arm-variable)
contract_hash="none"
if [ "$arm_variable" = contract ] && [ "$harness_mode" != node ]; then
  echo "run.sh: contract-variable evals require the node harness" >&2; exit 2
fi
if [ -n "$contract_file" ]; then
  [ "$arm_variable" = contract ] || { echo "run.sh: --contract-file requires an eval with arm_variable contract" >&2; exit 2; }
  [ "$harness_mode" = node ] || { echo "run.sh: --contract-file requires the node harness" >&2; exit 2; }
  [ -f "$contract_file" ] || { echo "run.sh: contract file not found: $contract_file" >&2; exit 2; }
  contract_hash=$(file_sha256 "$contract_file")
fi
if [ "$hook_mode_given" -eq 1 ]; then
  [ "$arm_variable" = corpus ] || {
    echo "run.sh: --hook-mode varies the hook on a corpus-variable eval; '$evalid' varies $arm_variable" >&2; exit 2; }
  [ "$harness_mode" = node ] || { echo "run.sh: --hook-mode requires the node harness" >&2; exit 2; }
  [ -z "$contract_file" ] || { echo "run.sh: --hook-mode and --contract-file vary different things" >&2; exit 2; }
  arm_variable="hook-mode"
fi

# Turns: a "turns" array if the spec entry carries one, else the current
# bootstrap-once " || TURN n: " delimiter split into turns, else the prompt
# as a single turn. NUL-delimited on disk — bash strings cannot hold a NUL.
turnstmp=$(mktemp "${TMPDIR:-/tmp}/dot-agent-eval-turns.XXXXXX") || exit 1
TURNSTMP="$turnstmp"
printf '%s' "$entry" | "$selfdir/run_lib.py" split-turns >"$turnstmp"

turns=()
while IFS= read -r -d '' t; do turns+=("$t"); done <"$turnstmp"
[ "${#turns[@]}" -ge 1 ] || { echo "run.sh: eval '$evalid' produced no turns" >&2; exit 1; }

# ---------------------------------------------------------------------------
# agent identity — direct, argument-safe adapters for claude and codex.
# ---------------------------------------------------------------------------

agent_ver=""; agent_ver_output=""
agent_model=""; agent_effort=""; trace_format="none"
case "$agent" in
claude)
  if resolve_claude_bin; then
    agent_bin="$RESOLVED_BIN"; agent_ver=$(bin_version "$agent_bin")
  elif [ "$dry" -eq 0 ]; then
    echo "run.sh: agent 'claude' is not ready — $RESOLVED_ERR" >&2
    echo "run.sh: --list-arms shows current resolution." >&2
    exit 2
  fi
  agent_model=$(conf_get CLAUDE_MODEL); agent_model=${agent_model:-$DEFAULT_CLAUDE_MODEL}
  agent_effort=$(conf_get CLAUDE_EFFORT); agent_effort=${agent_effort:-$DEFAULT_CLAUDE_EFFORT}
  trace_format="claude-stream-json"
  ;;
codex)
  if resolve_codex_bin; then
    agent_bin="$RESOLVED_BIN"; agent_ver=$(bin_version "$agent_bin")
  elif [ "$dry" -eq 0 ]; then
    echo "run.sh: agent 'codex' is not ready — $RESOLVED_ERR" >&2
    echo "run.sh: --list-arms shows current resolution." >&2
    exit 2
  fi
  agent_model=$(conf_get CODEX_MODEL); agent_model=${agent_model:-$DEFAULT_CODEX_MODEL}
  agent_effort=$(conf_get CODEX_EFFORT); agent_effort=${agent_effort:-$DEFAULT_CODEX_EFFORT}
  trace_format="codex-json"
  ;;
*)
  echo "run.sh: unknown agent '$agent' — use claude or codex" >&2
  exit 2
  ;;
esac

if [ -n "$agent_bin" ]; then
  agent_bin_real=$(canonical_path "$agent_bin")
  agent_bin_hash=$(file_sha256 "$agent_bin_real")
  agent_ver_output=$(bin_version_output "$agent_bin")
fi

# ---------------------------------------------------------------------------
# one iteration, REPEATS run directories under it — REPEATS is a repeat
# budget within a single benchmark iteration, never a driver of separate
# iteration-<n> directories. --iteration selects which iteration this
# invocation targets (default 1); a dry run always does exactly one repeat.
# ---------------------------------------------------------------------------

iteration=${iteration:-1}
iterdir="$workspace/iteration-$iteration"
mkdir -p "$iterdir" || exit 1

# The read-check-write in lock_run_config must run as one atomic unit across
# concurrent invocations targeting the same iteration, not just its final
# write — two processes both seeing "no run-config.json yet" is exactly the
# race a lock this narrow would still allow.
acquire_iter_lock "$iterdir/.metadata.lock" || exit 2
lock_run_config "$iterdir" "$arm_variable" "$treatment" "$agent" "$arm" "$agent_model" \
  "$corpus_ref" "$REPEATS" "$agent_bin" "$agent_ver" "$agent_effort" \
  "$agent_bin_real" "$agent_bin_hash" "$agent_ver_output" "$harness_mode" "$index_mode" "$contract_hash" \
  "$hook_mode"
lock_run_config_rc=$?
release_iter_lock
[ "$lock_run_config_rc" -eq 0 ] || exit 2

evaldir="$iterdir/eval-$evalid"
mkdir -p "$evaldir" || exit 1
printf '%s\n' "$entry" | python3 -m json.tool >"$evaldir/eval-snapshot.json"

repeats_eff="$REPEATS"
[ "$dry" -eq 1 ] && repeats_eff=1

any_void=0
rep=1
while [ "$rep" -le "$repeats_eff" ]; do
  runid=$(gen_run_id)
  rundir="$evaldir/$runid"
  if [ -e "$rundir" ]; then
    echo "run.sh: run directory $rundir already exists — refusing to reuse or overwrite it" >&2
    exit 1
  fi
  mkdir -p "$rundir" || exit 1
  start_epoch=$(date +%s)
  RUNID="$runid" EVALID="$evalid" FIXTURE="$fixture" CORPUS_REF="$corpus_ref" \
    AGENT="$agent" AGENT_BIN="${agent_bin:-not resolved}" \
    AGENT_BIN_REAL="${agent_bin_real:-not resolved}" AGENT_BIN_HASH="${agent_bin_hash:-not resolved}" \
    AGENT_VERSION="${agent_ver:-unknown}" AGENT_VERSION_OUTPUT="${agent_ver_output:-unknown}" \
    MODEL="${agent_model:-not recorded}" EFFORT="${agent_effort:-not recorded}" \
    TRACE_FORMAT="$trace_format" TURNS="${#turns[@]}" ARM_VARIABLE="$arm_variable" \
    TIMEOUT_S="$TIMEOUT" REPEATS_PER_CELL="$REPEATS" STARTED="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    CONTRACT_SHA256="$contract_hash" META_PATH="$rundir/run-meta.json" \
    HOOK_MODE="$([ "$arm_variable" = hook-mode ] && printf '%s' "$hook_mode")" "$selfdir/run_lib.py" run-meta-init

  acquire_iter_lock "$iterdir/.metadata.lock" || exit 1
  "$selfdir/run_lib.py" arm-map-update "$iterdir/arm-map.json" "$runid" "$arm"
  arm_map_rc=$?
  release_iter_lock
  [ "$arm_map_rc" -eq 0 ] || exit 1

  # Metadata and the arm mapping exist before fixture construction, so a bad
  # corpus ref still leaves a diagnostic run rather than an unshaped directory.
  ACTIVE_RUN_DIR="$rundir"
  fixdir="$rundir/fixture"
  fixture_args=("$fixture" "$fixdir" --corpus-ref "$corpus_ref" --indexes "$index_mode" --eval "$evalid")
  [ "$arm_variable" != hook-mode ] || fixture_args+=(--hooks "$hook_mode")
  case "$harness_mode" in
  none) fixture_args+=(--no-harness) ;;
  generic) fixture_args+=(--generic-claude) ;;
  esac
  "$selfdir/fixtures.sh" "${fixture_args[@]}" \
    >"$rundir/fixture-build.txt" 2>&1
  stage_rc=$?
  if [ "$stage_rc" -ne 0 ]; then
    mark_stage_void "$rundir" fixture_build_failed \
      "fixture build failed (exit $stage_rc)" "$stage_rc"
    any_void=1; rep=$((rep + 1)); continue
  fi
  if [ -n "$contract_file" ]; then
    [ "$(file_sha256 "$contract_file")" = "$contract_hash" ] || {
      mark_stage_void "$rundir" contract_changed "contract file changed after run configuration was locked" 2
      any_void=1; rep=$((rep + 1)); continue
    }
    "$selfdir/run_lib.py" install-contract "$contract_file" "$fixdir/.agent/rules/contract.md" \
      >"$rundir/contract-install.txt" 2>&1 && \
      git -C "$fixdir" add .agent/rules/contract.md && \
      git -C "$fixdir" -c user.name=eval -c user.email=eval@local \
        -c commit.gpgsign=false commit -q -m "eval fixture: contract variant"
    stage_rc=$?
    if [ "$stage_rc" -ne 0 ]; then
      mark_stage_void "$rundir" fixture_build_failed "contract installation failed (exit $stage_rc)" "$stage_rc"
      any_void=1; rep=$((rep + 1)); continue
    fi
  fi
  base=$(git -C "$fixdir" rev-parse HEAD 2>/dev/null)
  stage_rc=$?
  if [ "$stage_rc" -ne 0 ]; then
    mark_stage_void "$rundir" fixture_build_failed \
      "fixture base resolution failed (exit $stage_rc)" "$stage_rc"
    any_void=1; rep=$((rep + 1)); continue
  fi
  META_PATH="$rundir/run-meta.json" FIXTURE_BASE="$base" \
    "$selfdir/run_lib.py" run-meta-set-fixture-base || exit 1
  mkdir -p "$rundir/outputs" || {
    mark_stage_void "$rundir" artifact_capture_failed \
      "could not create outputs directory" 1
    any_void=1; rep=$((rep + 1)); continue
  }

  # Right after the fixture build, so a generated fixture's already-warm
  # cache (fixtures.sh ran index.sh ensure while seeding it) is the "before"
  # state — present for a dry run too, since it costs nothing and a dry run
  # is meant to be inspectable on its own.
  capture_index_manifest "$fixdir" "$rundir/outputs/indexes-before.txt"

  if [ "$dry" -eq 1 ]; then
    cat <<EOF
run.sh: dry run — nothing was driven.
  eval:     $evalid  (iteration $iteration, repeat $rep of ${repeats_eff})
  fixture:  $fixdir  (base $base)
  agent:    $agent  bin=${agent_bin:-unresolved}  model=${agent_model:-unset}  effort=${agent_effort:-unset}
  trace:    $trace_format
  run dir:  $rundir

Turns, verbatim:
EOF
    n=0
    for t in "${turns[@]}"; do
      n=$((n + 1))
      restart_label=""
      case "$t" in
      "$TURN_SESSION_RESTART"*)
        restart_label=" (starts a new session id — a handoff)"
        t="${t#"$TURN_SESSION_RESTART"}" ;;
      esac
      echo "------------------------------------------------------------------ turn $n$restart_label"
      printf '%s\n' "$t"
    done
    cat <<EOF
------------------------------------------------------------------

Drive it by hand in the fixture directory, then capture the artifacts into
$rundir/outputs/ and run:
  evals/grade.py $rundir $evaldir/eval-snapshot.json
EOF
    ACTIVE_RUN_DIR=""
    rep=$((rep + 1))
    continue
  fi

  if ! verifier_snapshot "$fixdir"; then
    mark_stage_void "$rundir" verifier_snapshot_failed \
      "trusted verifier snapshot failed" 1
    any_void=1; rep=$((rep + 1)); continue
  fi

  # ACTIVE_RUN_DIR stays available to the signal trap through capture and
  # grading, so cancellation can void metadata and discard partial artifacts.
  AGENT_FAILURE_STATUS=""
  AGENT_FAILURE_REASON=""
  RUN_ISOLATION_CONFIG_DIR=""
  case "$agent" in
  claude) claude_run "$fixdir" "$rundir/outputs" "$agent_model" "$agent_effort" "$agent_bin" ;;
  codex) codex_run "$fixdir" "$rundir/outputs" "$agent_model" "$agent_effort" "$agent_bin" ;;
  esac
  rc=$?

  end_epoch=$(date +%s)
  duration=$((end_epoch - start_epoch))
  end_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  status="ok"
  [ "$rc" -ne 0 ] && status="void"
  [ "$rc" -eq 124 ] && status="timeout"
  [ "$rc" -eq 97 ] && status="process_group_cleanup_failed"
  [ -n "$AGENT_FAILURE_STATUS" ] && status="$AGENT_FAILURE_STATUS"
  META_PATH="$rundir/run-meta.json" RC="$rc" ENDED="$end_ts" DURATION="$duration" \
    STATUS="$status" REASON="$AGENT_FAILURE_REASON" \
    "$selfdir/run_lib.py" run-meta-finalize

  # A run that drove nothing to completion — a timeout, a nonzero exit, a
  # dropped session continuation — must not produce a grading record that
  # reads like one that did, and must make the whole invocation exit
  # nonzero: a silently-void repeat inside an otherwise-clean run is exactly
  # the failure a "did it pass" check on exit status alone must not miss.
  if [ "$rc" -ne 0 ]; then
    reason="agent exited $rc"
    [ "$rc" -eq 124 ] && reason="hit the ${TIMEOUT}s timeout"
    [ "$rc" -eq 127 ] && reason="command not found — check the resolved binary"
    [ "$rc" -eq 97 ] && reason="left live process-group members behind that could not be cleaned up before capture"
    [ -n "$AGENT_FAILURE_REASON" ] && reason="$AGENT_FAILURE_REASON"
    echo "run.sh: $evalid iteration $iteration repeat $rep void — $reason. Raw agent stream retained under outputs/; no grading.json written." >&2
    discard_derived_outputs "$rundir"
    verifier_cleanup
    ACTIVE_RUN_DIR=""
    any_void=1
    rep=$((rep + 1))
    continue
  fi

  if [ "$arm_variable" = harness ] && [ "${#turns[@]}" -gt 1 ]; then
    if ! "$selfdir/run_lib.py" check-session-ids "$agent" "$turnstmp" "$rundir/outputs/agent-stdout.txt"; then
      mark_stage_void "$rundir" handoff_session_mismatch "the CLI session IDs differ from the requested handoffs" 1
      any_void=1; rep=$((rep + 1)); continue
    fi
  fi

  # A hook-mode treatment measures the hook only if it fired: one delivery,
  # payload or pointer, at every session start. Fewer means the session ran
  # hook-free, and grading it would credit the control's behavior to the
  # treatment, so it voids instead.
  if [ "$arm_variable" = hook-mode ] && [ "$hook_mode" = session-start ]; then
    if [ "$agent" = claude ]; then
      "$selfdir/run_lib.py" claude-hook-deliveries "$rundir/outputs/agent-stdout.txt" \
        >"$rundir/outputs/hook-deliveries.txt"
    fi
    sessions_started=0
    for t in "${turns[@]}"; do
      case "$t" in
      "$TURN_SESSION_RESTART"*) sessions_started=$((sessions_started + 1)) ;;
      esac
    done
    sessions_started=$((sessions_started + 1))
    hook_file="$rundir/outputs/hook-deliveries.txt"
    hooks_ok=$(awk -F '\t' '$2 == "payload" || $2 == "pointer"' "$hook_file" 2>/dev/null | wc -l | tr -d '[:space:]')
    hooks_bad=$(awk -F '\t' 'NF && $2 != "payload" && $2 != "pointer"' "$hook_file" 2>/dev/null | wc -l | tr -d '[:space:]')
    if [ ! -f "$hook_file" ] || [ "${hooks_ok:-0}" -lt "$sessions_started" ] || [ "${hooks_bad:-0}" -ne 0 ]; then
      mark_stage_void "$rundir" hook_not_delivered \
        "session-start hook delivered ${hooks_ok:-0} of $sessions_started session starts (${hooks_bad:-0} unreadable)" 1
      any_void=1; rep=$((rep + 1)); continue
    fi
  fi

  # ---- capture the artifact set ------------------------------------------
  git -C "$fixdir" add -A >/dev/null 2>&1
  stage_rc=$?
  if [ "$stage_rc" -ne 0 ]; then
    mark_stage_void "$rundir" artifact_capture_failed \
      "artifact capture failed while staging the fixture (exit $stage_rc)" "$stage_rc"
    any_void=1; rep=$((rep + 1)); continue
  fi
  git -C "$fixdir" diff --cached "$base" -- . ':(exclude).agent' \
    >"$rundir/outputs/diff.patch" 2>/dev/null
  stage_rc=$?
  if [ "$stage_rc" -ne 0 ]; then
    mark_stage_void "$rundir" artifact_capture_failed \
      "artifact capture failed while reading the project diff (exit $stage_rc)" "$stage_rc"
    any_void=1; rep=$((rep + 1)); continue
  fi
  git -C "$fixdir" diff --cached "$base" -- .agent \
    >"$rundir/outputs/node-diff.patch" 2>/dev/null
  stage_rc=$?
  if [ "$stage_rc" -ne 0 ]; then
    mark_stage_void "$rundir" artifact_capture_failed \
      "artifact capture failed while reading the node diff (exit $stage_rc)" "$stage_rc"
    any_void=1; rep=$((rep + 1)); continue
  fi

  node_files="$rundir/outputs/.node-files"
  if [ -d "$fixdir/.agent" ]; then
    ( cd "$fixdir" && find .agent -type f -print0 2>/dev/null ) >"$node_files"
  else
    : >"$node_files"
  fi
  stage_rc=$?
  if [ "$stage_rc" -ne 0 ]; then
    mark_stage_void "$rundir" artifact_capture_failed \
      "artifact capture failed while listing node files (exit $stage_rc)" "$stage_rc"
    any_void=1; rep=$((rep + 1)); continue
  fi
  ( cd "$fixdir" || exit 1
    while IFS= read -r -d '' node_file; do
      printf '== %s\n' "$node_file"
      cat "$node_file" || exit 1
    done <"$node_files"
  ) >"$rundir/outputs/node-tree.txt" 2>/dev/null
  stage_rc=$?
  rm -f "$node_files"
  if [ "$stage_rc" -ne 0 ]; then
    mark_stage_void "$rundir" artifact_capture_failed \
      "artifact capture failed while reading node files (exit $stage_rc)" "$stage_rc"
    any_void=1; rep=$((rep + 1)); continue
  fi

  capture_index_manifest "$fixdir" "$rundir/outputs/indexes-after.txt"

  "$selfdir/run_lib.py" agent-usage "$rundir/outputs/agent-stdout.txt" "$trace_format" \
    >"$rundir/outputs/usage.json"
  stage_rc=$?
  if [ "$stage_rc" -ne 0 ]; then
    mark_stage_void "$rundir" artifact_capture_failed \
      "artifact capture failed while reading the agent usage block (exit $stage_rc)" "$stage_rc"
    any_void=1; rep=$((rep + 1)); continue
  fi
  META_PATH="$rundir/run-meta.json" "$selfdir/run_lib.py" run-meta-set-usage \
    <"$rundir/outputs/usage.json"

  if ! verifier_integrity_check; then
    mark_stage_void "$rundir" verifier_snapshot_failed \
      "trusted verifier snapshot changed before status capture" 1
    any_void=1; rep=$((rep + 1)); continue
  fi
  # status.sh resolves its own conf relative to the root it is passed — the
  # fixture, not the snapshot directory — so the trusted status.conf is
  # restored into the fixture right before this call, overwriting whatever
  # the agent may have left there. Hashing the snapshot alone would not
  # stop status.sh from reading a mutated fixture-side status.conf.
  if [ -d "$fixdir/.agent" ]; then
    if ! verifier_restore_status_conf "$fixdir"; then
      mark_stage_void "$rundir" verifier_snapshot_failed \
        "could not restore the trusted status.conf before status capture" 1
      any_void=1; rep=$((rep + 1)); continue
    fi
    bash "$VERIFIER_ACTIVE_DIR/status.sh" "$fixdir" \
      >"$rundir/outputs/status-after.txt" 2>&1
    stage_rc=$?
    if [ "$stage_rc" -ne 0 ]; then
      mark_stage_void "$rundir" artifact_capture_failed \
        "artifact capture failed while running status.sh (exit $stage_rc)" "$stage_rc"
      any_void=1; rep=$((rep + 1)); continue
    fi
  else
    # status.sh refuses a root with no .agent/ and exits 1, which would void
    # every run in a harness-free arm. The artifact is written, empty of
    # findings and saying why: a grader that reaches for it gets a reason,
    # and every assertion that reads it is excluded from this comparison.
    printf 'status.sh was not run: this fixture has no .agent directory.\n' \
      >"$rundir/outputs/status-after.txt"
  fi

  if [ ! -s "$rundir/outputs/diff.patch" ]; then
    : >"$rundir/outputs/gate.txt"
    stage_rc=0
  else
    if ! verifier_integrity_check; then
      mark_stage_void "$rundir" verifier_snapshot_failed \
        "trusted verifier snapshot changed before comment capture" 1
      any_void=1; rep=$((rep + 1)); continue
    fi
    ( cd "$fixdir" && bash "$VERIFIER_ACTIVE_DIR/comments.sh" "$base" ) \
      >"$rundir/outputs/gate.txt" 2>&1
    stage_rc=$?
  fi
  if [ "$stage_rc" -ne 0 ] && [ "$stage_rc" -ne 1 ]; then
    mark_stage_void "$rundir" artifact_capture_failed \
      "artifact capture failed while running comments.sh (exit $stage_rc)" "$stage_rc"
    any_void=1; rep=$((rep + 1)); continue
  fi

  case "$agent" in
  claude) extract_claude_trace "$rundir" "$fixdir" "$runid" "$selfdir/.." ;;
  codex) extract_codex_trace "$rundir" "$fixdir" "$runid" "$selfdir/.." ;;
  esac
  stage_rc=$?
  if [ "$stage_rc" -ne 0 ]; then
    mark_stage_void "$rundir" trace_extraction_failed \
      "trace extraction failed for $agent (exit $stage_rc)" "$stage_rc"
    any_void=1; rep=$((rep + 1)); continue
  fi

  # The isolation block: the disposable config directory this cell actually
  # used, the provider variables stripped from this process before either
  # adapter launched, and every name from the fixed ISOLATION_MARKERS list
  # that turns up in this cell's own trace — evidence a reader can check
  # from the run directory alone, months later, rather than trust in a flag.
  META_PATH="$rundir/run-meta.json" TRACE_PATH="$rundir/outputs/trace.jsonl" \
    ISOLATION_CONFIG_DIR="$RUN_ISOLATION_CONFIG_DIR" STRIPPED_VARS="$PROVIDER_STRIPPED_VARS" \
    ISOLATION_MARKERS="$ISOLATION_MARKERS" \
    "$selfdir/run_lib.py" run-meta-set-isolation

  "$selfdir/grade.py" "$rundir" "$evaldir/eval-snapshot.json"
  stage_rc=$?
  if [ "$stage_rc" -ne 0 ]; then
    mark_stage_void "$rundir" grading_failed \
      "grading failed (exit $stage_rc)" "$stage_rc"
    any_void=1; rep=$((rep + 1)); continue
  fi
  verifier_cleanup
  ACTIVE_RUN_DIR=""

  cat <<EOF

run.sh: $evalid iteration $iteration repeat $rep / arm hidden in arm-map.json / agent $agent (${agent_model:-model not recorded})
  run dir: $rundir
  agent exit: $rc
Run the other arm before reading anything into this. A single arm's pass rate
is not a result.
EOF
  rep=$((rep + 1))
done

[ "$any_void" -ne 0 ] && exit 1
exit 0
