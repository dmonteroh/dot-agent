#!/usr/bin/env python3
"""evals/run_lib.py — the Python logic run.sh drives, as a module rather than
a scatter of `python3 -c` one-liners and heredocs embedded in bash strings.

run.sh stays the orchestrator: control flow, exit codes, locking, and
cleanup ordering all live there. Every subcommand here is a direct
extraction of one previously-inline block, with the same inputs (argv,
environment variable, or stdin — whichever the original block used, kept
exactly as it was) and the same output contract (stdout text, exit code, or
JSON file written). Untrusted or arbitrary-shaped content — eval turn text,
agent stdout, credential JSON, CLI help/version output — is never accepted
as a positional argument; it arrives the same way it always did, on stdin or
in an environment variable, so it never has to survive being built into a
shell command line.

Full documentation: evals/README.md.

Usage: run_lib.py <subcommand> [args...]
"""

import datetime
import hashlib
import json
import os
import re
import secrets
import signal
import subprocess
import sys
import time
import uuid

USAGE = """Usage: run_lib.py <subcommand> [args...]

Subcommands (one per extracted run.sh block; see run.sh for call sites):
  bin-version                            stdin: version text  -> stdout: token
  canonical-path <path>
  file-sha256 <path>
  gen-run-id
  codex-flag-check                       env: HELP_TEXT, FLAG
  run-with-timeout <secs> <stdinfile> <cwd> <pidfile> <argv...>
  cancel-run-meta                        env: META_PATH, RC, ENDED, DURATION
  mark-stage-void-meta                   env: META_PATH, STATUS, REASON, RC, ENDED, DURATION
  claude-auth-check-file                 env: CRED_PATH
  claude-auth-check-stdin                stdin: credential JSON
  codex-auth-check                       env: AUTH_PATH
  new-session-id                         -> a fresh UUID
  claude-turn-json                       env: TXT
  claude-count-results <stdout-path>     -> "<terminals> <successes> <invalid> <injected>"
  codex-terminal-counts <turnout-path>   env: TURNINDEX, EXPECTED_THREAD, SESSION_START
  codex-thread-id <stdout-path>
  extract-claude-trace <src> <trace-out> <transcript-out> <fixdir> <runid> <runner-root>
  extract-codex-trace <src> <trace-out> <transcript-out> <fixdir> <runid> <runner-root> [<deliveries>]
  claude-hook-deliveries <stdout-path>   -> "<session-id>\t<payload|pointer|unknown|failed>\t<call>" lines
  codex-hook-deliveries <codex-home>     -> "<thread-id>\t<payload|pointer|unknown>\t<call>" lines
  codex-hook-trust <bin> <project-trust> <fixdir>  env: CODEX_HOME  -> hooks.state TOML value
  lock-run-config-create                 env: IT AV TA AG AM MD CR RP AB AV2 AE AR AH AO HM IM CH HKM
  lock-run-config-update                 env: IT AV TA AG AM MD CR RP AB AV2 AE AR AH AO HM IM CH HKM
  eval-lookup                            env: EVALID, SPEC
  fixture-name                           stdin: eval entry JSON
  arm-variable                           env: SPEC   stdin: eval entry JSON
  install-contract <source> <target>     preserve fixture Project guardrails
  split-turns                            stdin: eval entry JSON
  check-session-ids <agent> <turns-file> <agent-stdout>
  arm-map-update <path> <runid> <arm>
  run-meta-init                          env: RUNID EVALID FIXTURE CORPUS_REF AGENT
                                               AGENT_BIN AGENT_BIN_REAL AGENT_BIN_HASH
                                               AGENT_VERSION AGENT_VERSION_OUTPUT MODEL
                                               EFFORT TRACE_FORMAT TURNS ARM_VARIABLE
                                               TIMEOUT_S REPEATS_PER_CELL STARTED META_PATH
                                               CONTRACT_SHA256 HOOK_MODE
  run-meta-set-fixture-base              env: META_PATH, FIXTURE_BASE
  agent-usage <stdout-path> <trace-format>  trace-format: claude-stream-json | codex-json
                                             -> stdout: JSON usage totals (null fields, not 0,
                                                for anything the stream never reported)
  run-meta-set-usage                     env: META_PATH   stdin: JSON from agent-usage
  run-meta-set-isolation                 env: META_PATH, TRACE_PATH, ISOLATION_CONFIG_DIR,
                                               STRIPPED_VARS, ISOLATION_MARKERS
  run-meta-finalize                      env: META_PATH RC ENDED DURATION STATUS REASON
"""


def die(msg):
    sys.stderr.write("run_lib.py: %s\n" % msg)
    sys.exit(2)


# ---------------------------------------------------------------------------
# small utilities
# ---------------------------------------------------------------------------

def cmd_bin_version(args):
    t = sys.stdin.read()
    m = re.search(r"[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.]+)?", t)
    print(m.group(0) if m else "")
    return 0


def cmd_canonical_path(args):
    print(os.path.realpath(args[0]))
    return 0


def cmd_file_sha256(args):
    h = hashlib.sha256()
    with open(args[0], "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    print(h.hexdigest())
    return 0


def cmd_gen_run_id(args):
    print("r" + secrets.token_hex(16))
    return 0


# ---------------------------------------------------------------------------
# executable resolution
# ---------------------------------------------------------------------------

def cmd_codex_flag_check(args):
    flag = re.escape(os.environ["FLAG"])
    text = os.environ["HELP_TEXT"]
    return 0 if re.search(r"(?<![A-Za-z0-9_-])" + flag + r"(?=$|[\s,=<\[])", text) else 1


# ---------------------------------------------------------------------------
# portable timeout — Python process groups, so a kill reaches every
# descendant a driven CLI spawned, not just the process run.sh started
# directly. No GNU coreutils; works on a stock macOS and on Linux.
#
# Runs argv as the leader of a new session (Python's start_new_session), so
# a timeout's kill -TERM/-KILL reaches the whole process group. Exit 124
# marks a timeout, the same convention GNU timeout uses. run.sh backgrounds
# this subcommand with `&` and reaps it with `wait`, so a signal delivered to
# run.sh still reaches this process through the same job-control machinery a
# plain background child would use.
# ---------------------------------------------------------------------------

def cmd_run_with_timeout(args):
    secs = float(args[0])
    stdin_path = args[1]
    cwd = None if args[2] == "-" else args[2]
    pid_path = args[3]
    argv = args[4:]

    stdin_fh = None
    if stdin_path != "-":
        stdin_fh = open(stdin_path, "rb")

    proc = None

    def group_exists():
        try:
            os.killpg(proc.pid, 0)
            return True
        except ProcessLookupError:
            return False
        except PermissionError:
            return True

    def terminate_process():
        if proc is None:
            return

        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except (ProcessLookupError, PermissionError):
            # macOS answers EPERM for a group it is still tearing down after
            # its leader was reaped. The wait below tells that from a live one.
            pass

        deadline = time.monotonic() + 5
        while group_exists() and time.monotonic() < deadline:
            proc.poll()
            time.sleep(0.05)
        if group_exists():
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            deadline = time.monotonic() + 5
            while group_exists() and time.monotonic() < deadline:
                proc.poll()
                time.sleep(0.05)

        if proc.poll() is None:
            proc.wait()

    def interrupted(signum, _frame):
        terminate_process()
        raise SystemExit(128 + signum)

    for handled in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(handled, interrupted)

    proc = subprocess.Popen(argv, stdin=stdin_fh, cwd=cwd, start_new_session=True)
    with open(pid_path, "w", encoding="ascii") as pf:
        pf.write(str(proc.pid))
    timed_out = False
    try:
        rc = proc.wait(timeout=secs)
    except subprocess.TimeoutExpired:
        timed_out = True
        terminate_process()
        rc = 124
    finally:
        if stdin_fh is not None:
            stdin_fh.close()

    if not timed_out:
        # The leader exiting on its own — success or failure — does not reap
        # any process-group member it left running. Clear the group before
        # returning control to the caller's artifact capture, the same way a
        # timeout or a forwarded signal already does above.
        terminate_process()

    if group_exists():
        # Cleanup itself failed to clear the group: fail closed rather than
        # report the leader's exit status as if capture were now safe to run
        # against a group that still has live members.
        sys.exit(97)
    sys.exit(rc)


# ---------------------------------------------------------------------------
# run-meta.json mutation — cancellation and void-stage marking
# ---------------------------------------------------------------------------

def cmd_cancel_run_meta(args):
    path = os.environ["META_PATH"]
    m = json.load(open(path, encoding="utf-8"))
    m["ended"] = os.environ["ENDED"]
    m["exit_status"] = int(os.environ["RC"])
    m["duration_seconds"] = int(os.environ["DURATION"])
    m["status"] = "cancelled"
    m["void"] = True
    with open(path, "w", encoding="utf-8") as f:
        json.dump(m, f, indent=2, sort_keys=True)
    return 0


def cmd_mark_stage_void_meta(args):
    path = os.environ["META_PATH"]
    m = json.load(open(path, encoding="utf-8"))
    m["ended"] = os.environ["ENDED"]
    m["exit_status"] = int(os.environ["RC"])
    m["duration_seconds"] = int(os.environ["DURATION"])
    m["status"] = os.environ["STATUS"]
    m["failure_reason"] = os.environ["REASON"]
    m["void"] = True
    with open(path, "w", encoding="utf-8") as f:
        json.dump(m, f, indent=2, sort_keys=True)
    return 0


# ---------------------------------------------------------------------------
# subscription-backed auth checks. Credential content stays off argv: the
# file-based check takes only a path (env CRED_PATH), and the Keychain check
# reads the JSON itself on stdin — the credential value is never a command
# line or an environment variable that a process listing could expose.
# ---------------------------------------------------------------------------

def _oauth_subscription_ok(data):
    oauth = data.get("claudeAiOauth")
    sub = oauth.get("subscriptionType") if isinstance(oauth, dict) else None
    return isinstance(sub, str) and bool(sub.strip())


def cmd_claude_auth_check_file(args):
    try:
        data = json.load(open(os.environ["CRED_PATH"], encoding="utf-8"))
    except Exception:
        return 1
    return 0 if _oauth_subscription_ok(data) else 1


def cmd_claude_auth_check_stdin(args):
    try:
        data = json.load(sys.stdin)
    except Exception:
        return 1
    return 0 if _oauth_subscription_ok(data) else 1


def cmd_codex_auth_check(args):
    try:
        data = json.load(open(os.environ["AUTH_PATH"], encoding="utf-8"))
    except Exception:
        return 1
    return 0 if data.get("auth_mode") == "chatgpt" else 1


# ---------------------------------------------------------------------------
# Claude adapter
# ---------------------------------------------------------------------------

def cmd_new_session_id(args):
    """A fresh session id for the Claude adapter's --session-id/--resume pair.

    The CLI requires a UUID. Generated here rather than in the shell so the
    adapter has no dependency on uuidgen, which is not everywhere, and so a
    malformed id can never reach --session-id.
    """
    print(uuid.uuid4())
    return 0


def cmd_claude_turn_json(args):
    print(json.dumps({"type": "user", "message": {"role": "user",
          "content": [{"type": "text", "text": os.environ["TXT"]}]}}))
    return 0


def _claude_result_is_injected(event):
    """True for a result that closes a turn the harness did not send.

    Claude Code emits one top-level `result` per turn its main loop ran, and
    that is not the same as one per turn fed in over --input-format
    stream-json. A session that dispatches a background subagent gets the
    agent's completion delivered back as a turn of its own: a fresh
    system/init, its own assistant messages, and its own `result`. Counting
    those as turn boundaries voided `groom-acts-on-flags` for doing exactly
    what the eval asks of it (2 terminal results for 1 turn sent, both
    successful) — a false positive in the crash detector, not a failure.

    The turn's initiator is on the result itself, in `origin.kind`: an
    injected continuation carries "task-notification" (also "auto-continuation",
    "channel", "peer" and friends), while a turn this harness wrote onto the
    CLI's stdin carries no `origin` at all. Verified against claude 2.1.245:
    one prompt that launched a background Agent produced two success results,
    the second and only the second carrying {"origin": {"kind":
    "task-notification"}}. Anything with an origin other than a plain human
    turn came from somewhere other than our input stream.
    """
    origin = event.get("origin")
    if not isinstance(origin, dict):
        return False
    return origin.get("kind") not in (None, "human")


def cmd_claude_count_results(args):
    terminals = 0
    successes = 0
    invalid = 0
    injected = 0
    for line in open(args[0], encoding="utf-8", errors="replace"):
        if not line.strip():
            continue
        try:
            event = json.loads(line)
        except ValueError:
            invalid += 1
            continue
        if not isinstance(event, dict):
            invalid += 1
            continue
        etype = event.get("type")
        if etype == "assistant":
            message = event.get("message")
            content = message.get("content") if isinstance(message, dict) else None
            if not isinstance(content, list):
                invalid += 1
                continue
            for item in content:
                if not isinstance(item, dict):
                    invalid += 1
                elif item.get("type") == "tool_use" and (
                        not isinstance(item.get("name"), str) or not item.get("name")
                        or not isinstance(item.get("input"), dict)):
                    invalid += 1
        if etype != "result":
            continue
        # Shape is checked on every result, ours or injected: a malformed one
        # is evidence about the stream itself, whoever's turn it closed.
        malformed = (not isinstance(event.get("subtype"), str)
                     or not isinstance(event.get("is_error"), bool))
        if malformed:
            invalid += 1
        if _claude_result_is_injected(event):
            injected += 1
            continue
        terminals += 1
        if malformed:
            continue
        if event.get("subtype") == "success" and event.get("is_error") is False:
            successes += 1
    print("%d %d %d %d" % (terminals, successes, invalid, injected))
    return 0


# ---------------------------------------------------------------------------
# Codex adapter
# ---------------------------------------------------------------------------

def cmd_codex_terminal_counts(args):
    completed = failed = errors = invalid = 0
    turnindex = int(os.environ["TURNINDEX"])
    expected_thread = os.environ.get("EXPECTED_THREAD", "")
    # A handoff turn opens a new thread exactly as turn 1 does, even though
    # its own turnindex is not 1 — SESSION_START is run.sh's flag for that,
    # set whenever this turn followed a |HANDOFF| separator.
    session_start = os.environ.get("SESSION_START") == "1"
    thread_started_ids = []
    for line in open(args[0], encoding="utf-8", errors="replace"):
        if not line.strip():
            continue
        try:
            event = json.loads(line)
        except ValueError:
            invalid += 1
            continue
        if not isinstance(event, dict):
            invalid += 1
            continue
        etype = event.get("type")
        if etype == "thread.started":
            tid = event.get("thread_id") or event.get("id")
            if not isinstance(tid, str) or not tid:
                invalid += 1
            else:
                thread_started_ids.append(tid)
        if etype in ("item.started", "item.completed"):
            item = event.get("item")
            if not isinstance(item, dict) or not isinstance(item.get("type") or item.get("item_type"), str):
                invalid += 1
            else:
                itype = item.get("type") or item.get("item_type")
                # Codex reports a tool call through both lifecycle events: the
                # start carries what was requested, the completion repeats it
                # with the result. Both are legitimate, so both are accepted
                # here; what keeps a call from being counted twice is trace
                # extraction, which takes a command from item.started and a
                # file change from item.completed and ignores the other. The
                # shape is still required on the event extraction reads.
                if itype == "command_execution":
                    if not isinstance(item.get("command") or item.get("cmd"), str):
                        invalid += 1
                elif itype == "file_change":
                    if etype == "item.completed":
                        changes = item.get("changes")
                        if not isinstance(changes, list) or any(
                                not isinstance(change, dict) or not isinstance(change.get("path"), str)
                                for change in changes):
                            invalid += 1
                elif itype == "agent_message" and not isinstance(item.get("text") or item.get("message") or "", str):
                    invalid += 1
        if etype == "turn.completed":
            completed += 1
        elif etype == "turn.failed":
            failed += 1
        elif etype == "error":
            errors += 1
    if turnindex == 1 or session_start:
        if len(thread_started_ids) != 1:
            invalid += 1
    else:
        if len(thread_started_ids) > 1:
            invalid += 1
        elif len(thread_started_ids) == 1 and thread_started_ids[0] != expected_thread:
            invalid += 1
    print("%d %d %d %d" % (completed, failed, errors, invalid))
    return 0


def cmd_codex_thread_id(args):
    tid = ""
    for line in open(args[0], encoding="utf-8", errors="replace"):
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            ev = json.loads(line)
        except ValueError:
            continue
        if ev.get("type") == "thread.started":
            tid = ev.get("thread_id") or ev.get("id") or ""
            break
    print(tid)
    return 0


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

def _root_pattern(root):
    parts = [re.escape(part) for part in root.split(os.sep) if part]
    return r"/+" + r"/+".join(parts)


def _root_aliases(root):
    """Every spelling one root can wear: as given, absolute, resolved, and
    both sides of macOS's /private alias. normalize_text matches literally,
    so a root it was never told about is a root it cannot strip."""
    out = {root.rstrip(os.sep), os.path.abspath(root), os.path.realpath(root)}
    for r in list(out):
        if r.startswith("/private/"):
            out.add(r[len("/private"):])
        else:
            out.add("/private" + r)
    return sorted({r for r in out if r and r != "/"}, key=len, reverse=True)


_NODE_PATH_RE = re.compile(r"(?:^|\s)/\S*/\.agent/")


def _reject_absolute(rec):
    for field in ("text", "path", "command"):
        v = rec.get(field)
        if isinstance(v, str) and _NODE_PATH_RE.search(v):
            die("trace record %d still carries an absolute node path (%s=%r) — "
                "the fixture root was not stripped, and a grader cannot read "
                "a path it cannot match" % (rec["seq"], field, v[:200]))


def _normalize_text_fn(fixture_roots, runner_roots):
    def normalize_text(value):
        value = value or ""
        for root in fixture_roots:
            pattern = _root_pattern(root)
            value = re.sub(pattern + r"/+", "", value)
            value = re.sub(pattern, ".", value)
        for root in runner_roots:
            pattern = _root_pattern(root)
            value = re.sub(pattern + r"/+", "<runner-root>/", value)
            value = re.sub(pattern, "<runner-root>", value)
        return value
    return normalize_text


# ---------------------------------------------------------------------------
# session-start hook evidence — a hook-mode treatment loads the node from a
# harness hook instead of a tool call. The hook's first line names what it
# delivered: the `status.sh --load` output ("follows"), or a pointer telling
# the agent to make that call itself ("over this hook's ... limit"). Only a
# delivered payload is a load, so only a payload becomes a trace event; a
# pointer leaves the load to the agent's own call, which the trace already
# records.
# ---------------------------------------------------------------------------

HOOK_HEADER = "dot-agent session-start hook: "


def _hook_delivery(text):
    """(kind, call) for a session-start hook's output, or None for other text.

    kind is "payload", "pointer", or "unknown"."""
    if not isinstance(text, str):
        return None
    first = text.lstrip().split("\n", 1)[0]
    if not first.startswith(HOOK_HEADER):
        return None
    m = re.search(r"`([^`]+)`", first)
    call = m.group(1) if m else ""
    if " follows, run for this session." in first:
        return "payload", call
    if " over this hook's " in first:
        return "pointer", call
    return "unknown", call


def _hook_event(seq, call, run_id):
    """The trace event for a delivered load. It reads as the call it stands
    for, so status.sh assertions count it, and its own event type and tool keep
    it distinguishable from a call the agent made."""
    return {"seq": seq, "event": "hook", "tool": "session-start", "action": "execute",
            "text": "hook:execute:%s" % call, "command": call,
            "timestamp": datetime.datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ"),
            "run_id": run_id}


def cmd_claude_hook_deliveries(args):
    """One "<session-id>\t<kind>\t<call>" line per session-start hook response in a
    Claude stream-json capture made with --include-hook-events."""
    for line in open(args[0], encoding="utf-8", errors="replace"):
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            ev = json.loads(line)
        except ValueError:
            continue
        if (ev.get("type") != "system" or ev.get("subtype") != "hook_response"
                or ev.get("hook_event") != "SessionStart"):
            continue
        d = _hook_delivery(ev.get("stdout") or ev.get("output"))
        if d is None:
            continue
        kind = d[0] if ev.get("exit_code") == 0 else "failed"
        print("%s\t%s\t%s" % (ev.get("session_id") or "", kind, d[1]))
    return 0


def cmd_codex_hook_deliveries(args):
    """One "<thread-id>\t<kind>\t<call>" line per session-start hook output Codex
    recorded in the rollouts under a disposable CODEX_HOME. The --json event
    stream carries no hook events; the rollout keeps the developer message the
    hook became."""
    root = os.path.join(args[0], "sessions")
    found = []
    for dirpath, _dirs, files in os.walk(root):
        for name in files:
            if not name.endswith(".jsonl"):
                continue
            thread = ""
            for line in open(os.path.join(dirpath, name), encoding="utf-8", errors="replace"):
                try:
                    ev = json.loads(line)
                except ValueError:
                    continue
                payload = ev.get("payload") if isinstance(ev.get("payload"), dict) else {}
                if ev.get("type") == "session_meta":
                    thread = str(payload.get("id") or "")
                    continue
                if (ev.get("type") != "response_item" or payload.get("type") != "message"
                        or payload.get("role") != "developer"):
                    continue
                for item in payload.get("content") or []:
                    d = _hook_delivery(item.get("text") if isinstance(item, dict) else None)
                    if d is not None:
                        found.append((ev.get("timestamp") or "", thread, d[0], d[1]))
    for _ts, thread, kind, call in sorted(found):
        print("%s\t%s\t%s" % (thread, kind, call))
    return 0


def cmd_codex_hook_trust(args):
    """Prints the hooks.state TOML value that trusts this fixture's own
    session-start hook for one invocation, read from Codex itself.

    Codex runs a project hook only when its definition's hash is trusted, and
    a disposable CODEX_HOME read with --ignore-user-config holds no trust. The
    hash belongs to Codex, so it is asked for rather than computed here:
    app-server's hooks/list reports each hook's key and current hash. Exactly
    one project session_start hook running .agent/scripts/session-start.sh
    must be listed, or this fails and the run voids.
    usage: codex-hook-trust <codex-bin> <project-trust-value> <fixdir>
    env:   CODEX_HOME (the disposable home)
    """
    import select
    bin_, project_trust, fixdir = args[:3]
    fixdir = os.path.realpath(fixdir)
    proc = subprocess.Popen([bin_, "-c", "projects=" + project_trust, "app-server"],
                            cwd=fixdir, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, text=True)
    deadline = time.time() + 60

    def send(msg):
        proc.stdin.write(json.dumps(msg) + "\n")
        proc.stdin.flush()

    def wait_for(msg_id):
        buf = ""
        while time.time() < deadline:
            ready, _, _ = select.select([proc.stdout], [], [], max(0.0, deadline - time.time()))
            if not ready:
                break
            line = proc.stdout.readline()
            if not line:
                break
            buf = line.strip()
            try:
                m = json.loads(buf)
            except ValueError:
                continue
            if m.get("id") == msg_id:
                return m
        return None

    try:
        send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
              "params": {"clientInfo": {"name": "dot-agent-evals", "version": "1"}}})
        if wait_for(1) is None:
            die("codex app-server did not answer initialize")
        send({"jsonrpc": "2.0", "method": "initialized"})
        send({"jsonrpc": "2.0", "id": 2, "method": "hooks/list", "params": {"cwds": [fixdir]}})
        resp = wait_for(2)
    finally:
        try:
            proc.stdin.close()
        except OSError:
            pass
        proc.terminate()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
    if resp is None or "result" not in resp:
        die("codex app-server did not answer hooks/list")
    hooks = [h for d in resp["result"].get("data", []) for h in d.get("hooks", [])
             if h.get("source") == "project" and h.get("eventName") == "sessionStart"
             and ".agent/scripts/session-start.sh" in (h.get("command") or "")]
    if len(hooks) != 1:
        die("expected one project session-start hook in %s, found %d" % (fixdir, len(hooks)))
    print('{%s={trusted_hash=%s}}' % (json.dumps(hooks[0]["key"]), json.dumps(hooks[0]["currentHash"])))
    return 0


def cmd_extract_claude_trace(args):
    src, trace_out, transcript_out, fixdir, run_id, runner_root = args[:6]
    fixdir_real = os.path.realpath(fixdir)
    fixture_roots = _root_aliases(fixdir)
    runner_roots = _root_aliases(runner_root)
    normalize_text = _normalize_text_fn(fixture_roots, runner_roots)

    def relpath(p):
        if not p:
            return p
        ap = p if os.path.isabs(p) else os.path.join(fixdir_real, p)
        ap = os.path.realpath(ap)
        if ap.startswith(fixdir_real + os.sep):
            return ap[len(fixdir_real) + 1:]
        return normalize_text(p)

    TOOL_ACTION = {"Read": "read", "Write": "write", "Edit": "write",
                   "Bash": "execute", "Grep": "search", "Glob": "search"}

    seq = 0
    transcript = []
    with open(trace_out, "w", encoding="utf-8") as tf:
        for line in open(src, encoding="utf-8", errors="replace"):
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                ev = json.loads(line)
            except ValueError:
                continue
            etype = ev.get("type")

            # The turn's transcript line is its final result, never an
            # intermediate assistant text block — those can be planning prose
            # the harness itself never treated as the deliverable.
            if etype == "result":
                t = (ev.get("result") or "").strip()
                transcript.append(t)
                continue

            if (etype == "system" and ev.get("subtype") == "hook_response"
                    and ev.get("hook_event") == "SessionStart" and ev.get("exit_code") == 0):
                d = _hook_delivery(ev.get("stdout") or ev.get("output"))
                if d is not None and d[0] == "payload":
                    rec = _hook_event(seq, normalize_text(d[1]), run_id)
                    _reject_absolute(rec)
                    tf.write(json.dumps(rec) + "\n")
                    seq += 1
                continue

            if etype != "assistant":
                continue
            for item in (ev.get("message", {}) or {}).get("content", []) or []:
                if not isinstance(item, dict) or item.get("type") != "tool_use":
                    continue
                name = item.get("name", "")
                inp = item.get("input", {}) or {}
                action = TOOL_ACTION.get(name, "other")
                rec = {"seq": seq, "event": "call", "tool": name, "action": action,
                       "timestamp": datetime.datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ"),
                       "run_id": run_id}
                if action in ("read", "write", "search"):
                    path = normalize_text(relpath(inp.get("file_path") or inp.get("path") or inp.get("pattern") or ""))
                    rec["text"] = normalize_text("%s:%s" % (action, path) if path else "%s:%s" % (action, name))
                    if path:
                        rec["path"] = path
                elif action == "execute":
                    command = normalize_text(inp.get("command", ""))
                    rec["text"] = "execute:%s" % command
                    rec["command"] = command
                else:
                    rec["text"] = "other:%s" % name
                _reject_absolute(rec)
                tf.write(json.dumps(rec) + "\n")
                seq += 1

    with open(transcript_out, "a", encoding="utf-8") as xf:
        for n, t in enumerate(transcript, 1):
            xf.write("## Turn %d\n" % n)
            xf.write((t if t else "[empty final response]") + "\n\n")
    return 0


def cmd_extract_codex_trace(args):
    src, trace_out, transcript_out, fixdir, run_id, runner_root = args[:6]
    # Optional: codex-hook-deliveries output. A thread whose start delivered
    # the load gets its hook event where the stream opens that thread.
    delivered = {}
    if len(args) > 6 and args[6]:
        for line in open(args[6], encoding="utf-8"):
            thread, _, rest = line.rstrip("\n").partition("\t")
            kind, _, call = rest.partition("\t")
            if kind == "payload" and thread not in delivered:
                delivered[thread] = call
    fixdir_real = os.path.realpath(fixdir)
    fixture_roots = _root_aliases(fixdir)
    runner_roots = _root_aliases(runner_root)
    normalize_text = _normalize_text_fn(fixture_roots, runner_roots)

    def relpath(p):
        if not p:
            return p
        ap = p if os.path.isabs(p) else os.path.join(fixdir_real, p)
        ap = os.path.realpath(ap)
        if ap.startswith(fixdir_real + os.sep):
            return ap[len(fixdir_real) + 1:]
        return normalize_text(p)

    def ts():
        return datetime.datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ")

    seq = 0
    transcript = []
    last_agent_message = None
    with open(trace_out, "w", encoding="utf-8") as tf:
        for line in open(src, encoding="utf-8", errors="replace"):
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                ev = json.loads(line)
            except ValueError:
                continue
            etype = ev.get("type")

            if etype == "thread.started" and ev.get("thread_id") in delivered:
                call = delivered.pop(ev.get("thread_id"))
                rec = _hook_event(seq, normalize_text(call), run_id)
                _reject_absolute(rec)
                tf.write(json.dumps(rec) + "\n")
                seq += 1
                continue

            if etype == "turn.completed":
                # The last agent_message seen before this turn closes is that
                # turn's deliverable; nothing before it and nothing after.
                transcript.append(last_agent_message or "")
                last_agent_message = None
                continue

            item = ev.get("item") if isinstance(ev.get("item"), dict) else None
            if item is None:
                continue
            itype = item.get("item_type") or item.get("type")

            if etype == "item.completed" and itype == "agent_message":
                t = (item.get("text") or item.get("message") or "").strip()
                if t:
                    last_agent_message = t
                continue

            # Codex reports both lifecycle events for a call. Counting one
            # event per call is what keeps a command from appearing twice in
            # the trace: a command is taken where the command text is final
            # (its start), a file change where the change list is (its
            # completion), and the other event for each is ignored.
            if etype == "item.started" and itype == "command_execution":
                command = normalize_text(item.get("command") or item.get("cmd") or "")
                rec = {"seq": seq, "event": "call", "tool": "codex.command_execution",
                       "action": "execute", "text": "execute:%s" % command, "command": command,
                       "timestamp": ts(), "run_id": run_id}
                _reject_absolute(rec)
                tf.write(json.dumps(rec) + "\n")
                seq += 1
            elif etype == "item.completed" and itype == "file_change":
                for chg in item.get("changes") or []:
                    if not isinstance(chg, dict):
                        continue
                    path = normalize_text(relpath(chg.get("path") or ""))
                    kind = (chg.get("kind") or "modify").lower()
                    action = "read" if kind == "read" else "write"
                    rec = {"seq": seq, "event": "call", "tool": "codex.file_change",
                           "action": action, "text": normalize_text("%s:%s" % (action, path)), "path": path,
                           "timestamp": ts(), "run_id": run_id}
                    _reject_absolute(rec)
                    tf.write(json.dumps(rec) + "\n")
                    seq += 1

    with open(transcript_out, "a", encoding="utf-8") as xf:
        for n, t in enumerate(transcript, 1):
            xf.write("## Turn %d\n" % n)
            xf.write((t if t else "[empty final response]") + "\n\n")
    return 0


# ---------------------------------------------------------------------------
# run-config lock — records the comparison design once per iteration
# directory and refuses a later run that would silently move it. Every
# held-constant input — arm variable, repeat budget, and per-agent resolved
# bin path, CLI version, model and effort — is immutable once recorded.
# ---------------------------------------------------------------------------

def _arm_variable_locks(av):
    """What an arm_variable of `av` holds constant across the two arms.

    `corpus` is the one case that does *not* lock the corpus ref, because the
    corpus ref is what it varies. Every other value — `agent`, `node-mode`,
    `contract`, and anything this function has never heard of — locks
    the corpus ref by default. That default is the fail-closed case: an
    unrecognized arm_variable still gets a lock and still refuses a run that
    drifts it, rather than silently comparing two cells that were never held
    to the same design. `node-mode` additionally locks agent and model: it is
    a paired control on the node's index mode alone, so all three (agent,
    model, and corpus ref) have to hold still for the comparison to be
    attributable to node-mode and nothing else. `contract` holds the same
    agent and model fixed while a separate lock holds harness and index mode.
    `hook-mode` locks the same set as `contract`; its arms differ only in
    whether the fixture keeps the session-start hook.
    """
    lock_agent_model = av in ("corpus", "node-mode", "contract", "hook-mode", "harness")
    lock_corpus_ref = av != "corpus"
    return lock_agent_model, lock_corpus_ref


def _arm_entry():
    """One arm's recorded inputs. hook_mode is present only in a hook-mode
    comparison, so every run-config.json written before that variable existed
    still matches what a resumed run records."""
    entry = {"agent": os.environ["AG"], "corpus_ref": os.environ["CR"],
             "model": os.environ["MD"], "effort": os.environ["AE"] or None,
             "harness": os.environ.get("HM") or "node",
             "index_mode": os.environ.get("IM") or "manual",
             "contract_sha256": os.environ.get("CH") or "none"}
    if os.environ.get("AV") == "hook-mode":
        entry["hook_mode"] = os.environ.get("HKM") or "none"
    return entry


def cmd_lock_run_config_create(args):
    av = os.environ["AV"]
    lock_agent_model, lock_corpus_ref = _arm_variable_locks(av)
    cfg = {
        "treatment_arm": os.environ["TA"],
        "arm_variable": av,
        "locked_agent": os.environ["AG"] if lock_agent_model else None,
        "locked_model": os.environ["MD"] if lock_agent_model else None,
        "locked_corpus_ref": os.environ["CR"] if lock_corpus_ref else None,
        "locked_harness": os.environ.get("HM") if av in ("contract", "hook-mode") else None,
        "locked_index_mode": os.environ.get("IM") if av in ("contract", "hook-mode", "harness") else None,
        "repeats_per_cell": int(os.environ["RP"]),
        "arms": {os.environ["AM"]: _arm_entry()},
        "resolved": {
            os.environ["AG"]: {"bin": os.environ["AB"] or None,
                                "bin_realpath": os.environ["AR"] or None,
                                "bin_sha256": os.environ["AH"] or None,
                                "version": os.environ["AV2"] or None,
                                "version_output": os.environ["AO"] or None,
                                "model": os.environ["MD"], "effort": os.environ["AE"] or None}
        },
    }
    path = os.path.join(os.environ["IT"], "run-config.json")
    tmp = path + ".tmp-%d" % os.getpid()
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2, sort_keys=True)
    os.replace(tmp, path)
    return 0


def cmd_lock_run_config_update(args):
    path = os.path.join(os.environ["IT"], "run-config.json")
    cfg = json.load(open(path, encoding="utf-8"))
    errs = []
    ta = os.environ.get("TA")
    if ta and ta != cfg["treatment_arm"]:
        errs.append("treatment arm %r != recorded %r" % (ta, cfg["treatment_arm"]))
    if os.environ["AV"] != cfg["arm_variable"]:
        errs.append("arm variable %r != recorded %r" % (os.environ["AV"], cfg["arm_variable"]))
    if int(os.environ["RP"]) != cfg["repeats_per_cell"]:
        errs.append("repeat budget %s != recorded %s" % (os.environ["RP"], cfg["repeats_per_cell"]))
    av = cfg["arm_variable"]
    lock_agent_model, lock_corpus_ref = _arm_variable_locks(av)
    if lock_agent_model:
        if os.environ["AG"] != cfg["locked_agent"]:
            errs.append("agent %r != recorded %r for a %s-variable comparison" % (os.environ["AG"], cfg["locked_agent"], av))
        if os.environ["MD"] != cfg["locked_model"]:
            errs.append("model %r != recorded %r for a %s-variable comparison" % (os.environ["MD"], cfg["locked_model"], av))
    if lock_corpus_ref:
        if os.environ["CR"] != cfg["locked_corpus_ref"]:
            errs.append("corpus-ref (target revision) %r != recorded %r for a %s-variable comparison" % (os.environ["CR"], cfg["locked_corpus_ref"], av))
    if av in ("contract", "hook-mode"):
        if os.environ.get("HM") != cfg.get("locked_harness"):
            errs.append("harness drifted in a %s-variable comparison" % av)
    if av in ("contract", "hook-mode", "harness"):
        if os.environ.get("IM") != cfg.get("locked_index_mode"):
            errs.append("index mode drifted in a %s-variable comparison" % av)
    resolved = cfg.setdefault("resolved", {})
    ag = os.environ["AG"]
    arms = cfg.setdefault("arms", {})
    arm = os.environ["AM"]
    arm_entry = _arm_entry()
    prior_arm = arms.get(arm)
    if av == "harness" and any(name != arm and other["harness"] == arm_entry["harness"]
                               for name, other in arms.items()):
        errs.append("the other arm already uses the %s harness" % arm_entry["harness"])
    if prior_arm is not None and prior_arm != arm_entry:
        errs.append("arm %r configuration drifted: %r != recorded %r" % (arm, arm_entry, prior_arm))
    new_entry = {"bin": os.environ["AB"] or None,
                 "bin_realpath": os.environ["AR"] or None,
                 "bin_sha256": os.environ["AH"] or None,
                 "version": os.environ["AV2"] or None,
                 "version_output": os.environ["AO"] or None,
                 "model": os.environ["MD"], "effort": os.environ["AE"] or None}
    prior = resolved.get(ag)
    if prior is not None and prior != new_entry:
        errs.append("resolved %s configuration drifted: %r != recorded %r — binary identity, CLI version, model and effort are held constant for the life of this iteration" % (ag, new_entry, prior))
    if errs:
        sys.stderr.write("run.sh: this run violates the comparison recorded in %s:\n" % path)
        for e in errs:
            sys.stderr.write("  - %s\n" % e)
        return 2
    resolved[ag] = new_entry
    arms[arm] = arm_entry
    tmp = path + ".tmp-%d" % os.getpid()
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2, sort_keys=True)
    os.replace(tmp, path)
    return 0


# ---------------------------------------------------------------------------
# eval-spec entry lookup, fixture name, arm variable, and turn splitting
# ---------------------------------------------------------------------------

def cmd_eval_lookup(args):
    spec = json.load(open(os.environ["SPEC"], encoding="utf-8"))
    for e in spec["evals"]:
        if e["id"] == os.environ["EVALID"]:
            json.dump(e, sys.stdout)
            return 0
    return 1


def cmd_fixture_name(args):
    print(json.load(sys.stdin)["fixture"])
    return 0


def cmd_arm_variable(args):
    e = json.load(sys.stdin)
    default = json.load(open(os.environ["SPEC"], encoding="utf-8"))["arms"]["variable"]
    print(e.get("arm_variable") or default)
    return 0


def cmd_install_contract(args):
    source, target = args
    with open(source, encoding="utf-8") as f:
        variant = f.read().rstrip() + "\n"
    with open(target, encoding="utf-8") as f:
        original = f.read()
    marker = "## Project guardrails\n"
    if marker not in original or marker in variant or "## Quality bar\n" in variant:
        die("contract variant must omit Project guardrails and Quality bar")
    if not variant.startswith("# ") or len(variant.split()) < 50:
        die("contract variant needs a title and substantive text")
    guardrails = original[original.index(marker):]
    with open(target, "w", encoding="utf-8") as f:
        f.write(variant.rstrip() + "\n\n" + guardrails)
    return 0


# A turn preceded by " |HANDOFF| " instead of " || " starts a fresh session
# instead of resuming the one in progress — run.sh's claude_run/codex_run
# strip this exact byte before the turn ever reaches an adapter. One byte,
# not a word, so it can never collide with genuine prompt text and never
# needs escaping on either side of the pipe this crosses.
TURN_SESSION_RESTART = "\x1e"
SPLIT_SEP = re.compile(r" \|\| | \|HANDOFF\| ")


def cmd_split_turns(args):
    e = json.load(sys.stdin)
    turns = e.get("turns")
    if not turns:
        prompt = e.get("prompt", "")
        if SPLIT_SEP.search(prompt):
            pieces = []
            restart_before = []
            pos = 0
            for m in SPLIT_SEP.finditer(prompt):
                pieces.append(prompt[pos:m.start()])
                restart_before.append(m.group(0).strip() == "|HANDOFF|")
                pos = m.end()
            pieces.append(prompt[pos:])
            turns = []
            for i, piece in enumerate(pieces):
                text = re.sub(r"^TURN\s+\d+:\s*", "", piece.strip())
                if i > 0 and restart_before[i - 1]:
                    text = TURN_SESSION_RESTART + text
                turns.append(text)
        else:
            turns = [prompt]
    sys.stdout.buffer.write(("\0".join(turns) + "\0").encode("utf-8"))
    return 0


def cmd_check_session_ids(args):
    agent, turns_path, stream_path = args
    with open(turns_path, "rb") as turns:
        starts = [i == 0 or turn.startswith(TURN_SESSION_RESTART.encode())
                  for i, turn in enumerate(turns.read().split(b"\0")[:-1])]
    sessions = []
    current = None
    with open(stream_path, encoding="utf-8") as stream:
        for line in stream:
            if not line.strip():
                continue
            event = json.loads(line)
            kind = event.get("type")
            if agent == "claude" and kind == "result" and not _claude_result_is_injected(event):
                sessions.append(event.get("session_id"))
            elif agent == "codex" and kind == "thread.started":
                current = event.get("thread_id") or event.get("id")
            elif agent == "codex" and kind == "turn.completed":
                sessions.append(current)
    if len(sessions) != len(starts):
        die("turn count differs from the completed sessions recorded by the CLI")
    for i, (start, session) in enumerate(zip(starts, sessions)):
        if not isinstance(session, str) or not session:
            die("missing session ID at turn %d" % (i + 1))
        if start and session in sessions[:i]:
            die("handoff reused a previous session ID at turn %d" % (i + 1))
        if not start and session != sessions[i - 1]:
            die("resumed turn %d started a different session" % (i + 1))
    return 0


def cmd_arm_map_update(args):
    path, runid, arm = args[0], args[1], args[2]
    m = json.load(open(path, encoding="utf-8")) if os.path.exists(path) else {}
    m[runid] = arm
    tmp = path + ".tmp-%d" % os.getpid()
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(m, f, indent=2, sort_keys=True)
    os.replace(tmp, path)
    return 0


# ---------------------------------------------------------------------------
# run-meta.json construction and updates
# ---------------------------------------------------------------------------

def cmd_run_meta_init(args):
    cfg = {
        "run_id": os.environ["RUNID"],
        "eval": os.environ["EVALID"],
        "fixture": os.environ["FIXTURE"],
        "fixture_base": None,
        "corpus_ref": os.environ["CORPUS_REF"],
        "agent": os.environ["AGENT"],
        "agent_bin": os.environ["AGENT_BIN"],
        "agent_bin_realpath": os.environ["AGENT_BIN_REAL"],
        "agent_bin_sha256": os.environ["AGENT_BIN_HASH"],
        "agent_version": os.environ["AGENT_VERSION"],
        "agent_version_output": os.environ["AGENT_VERSION_OUTPUT"],
        "model": os.environ["MODEL"],
        "effort": os.environ["EFFORT"],
        "trace_format": os.environ["TRACE_FORMAT"],
        "turns": int(os.environ["TURNS"]),
        "arm_variable": os.environ["ARM_VARIABLE"],
        "contract_sha256": os.environ.get("CONTRACT_SHA256") or "none",
        "timeout_s": int(os.environ["TIMEOUT_S"]),
        "repeats_per_cell": int(os.environ["REPEATS_PER_CELL"]),
        "started": os.environ["STARTED"],
        "status": "building_fixture",
    }
    if os.environ.get("HOOK_MODE"):
        cfg["hook_mode"] = os.environ["HOOK_MODE"]
    with open(os.environ["META_PATH"], "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2, sort_keys=True)
    return 0


def cmd_run_meta_set_fixture_base(args):
    path = os.environ["META_PATH"]
    m = json.load(open(path, encoding="utf-8"))
    m["fixture_base"] = os.environ["FIXTURE_BASE"]
    m["status"] = "running"
    with open(path, "w", encoding="utf-8") as f:
        json.dump(m, f, indent=2, sort_keys=True)
    return 0


_USAGE_FIELDS = ("input_tokens", "cache_creation_input_tokens",
                  "cache_read_input_tokens", "output_tokens", "usd")


def cmd_agent_usage(args):
    # One pass over the canonical stdout, whichever adapter wrote it. A field
    # no record carried is null, never 0 — a 0 claims the run used nothing, a
    # null admits the CLI never reported the field. A stream with no usage
    # block at all still exits 0: an older CLI must not void a run over a
    # field it never had.
    stdout_path, trace_format = args[0], args[1]
    totals = {k: None for k in _USAGE_FIELDS}

    def add(field, value):
        if value is None:
            return
        totals[field] = (totals[field] or 0) + value

    with open(stdout_path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                ev = json.loads(line)
            except ValueError:
                continue
            if trace_format == "claude-stream-json":
                if ev.get("type") != "result":
                    continue
                usage = ev.get("usage") or {}
                add("input_tokens", usage.get("input_tokens"))
                add("cache_creation_input_tokens", usage.get("cache_creation_input_tokens"))
                add("cache_read_input_tokens", usage.get("cache_read_input_tokens"))
                add("output_tokens", usage.get("output_tokens"))
                add("usd", ev.get("total_cost_usd"))
            elif trace_format == "codex-json":
                if ev.get("type") != "turn.completed":
                    continue
                usage = ev.get("usage") or {}
                add("input_tokens", usage.get("input_tokens"))
                add("output_tokens", usage.get("output_tokens"))
                add("cache_read_input_tokens", usage.get("cached_input_tokens"))
                # Codex reports no cost; usd stays null.

    print(json.dumps(totals, sort_keys=True))
    return 0


def cmd_run_meta_set_usage(args):
    path = os.environ["META_PATH"]
    usage = json.load(sys.stdin)
    m = json.load(open(path, encoding="utf-8"))
    m["usage"] = usage
    with open(path, "w", encoding="utf-8") as f:
        json.dump(m, f, indent=2, sort_keys=True)
    return 0


def cmd_run_meta_set_isolation(args):
    """Writes the isolation block: the disposable config directory this cell
    actually used, the provider variables run.sh stripped from its own
    process before either adapter launched (quoted here rather than kept in
    sync by hand), and every name from the fixed ISOLATION_MARKERS list that
    turns up in this cell's own trace.jsonl. The scan is a fixed list, never
    a discovered name, so grading a new personal skill never depends on
    someone having already named it here.
    """
    path = os.environ["META_PATH"]
    m = json.load(open(path, encoding="utf-8"))
    trace_path = os.environ.get("TRACE_PATH", "")
    text = ""
    if trace_path and os.path.isfile(trace_path):
        with open(trace_path, encoding="utf-8", errors="replace") as fh:
            text = fh.read()
    markers = [w for w in os.environ.get("ISOLATION_MARKERS", "").split() if w]
    found = sorted(set(w for w in markers if w in text))
    m["isolation"] = {
        "config_dir": os.environ.get("ISOLATION_CONFIG_DIR") or None,
        "stripped_vars": sorted(os.environ.get("STRIPPED_VARS", "").split()),
        "unshipped_names_found": found,
    }
    with open(path, "w", encoding="utf-8") as f:
        json.dump(m, f, indent=2, sort_keys=True)
    return 0


def cmd_run_meta_finalize(args):
    path = os.environ["META_PATH"]
    m = json.load(open(path, encoding="utf-8"))
    m["ended"] = os.environ["ENDED"]
    m["exit_status"] = int(os.environ["RC"])
    m["duration_seconds"] = int(os.environ["DURATION"])
    m["status"] = os.environ["STATUS"]
    m["void"] = int(os.environ["RC"]) != 0
    if os.environ["REASON"]:
        m["failure_reason"] = os.environ["REASON"]
    with open(path, "w", encoding="utf-8") as f:
        json.dump(m, f, indent=2, sort_keys=True)
    return 0


COMMANDS = {
    "bin-version": cmd_bin_version,
    "canonical-path": cmd_canonical_path,
    "file-sha256": cmd_file_sha256,
    "gen-run-id": cmd_gen_run_id,
    "codex-flag-check": cmd_codex_flag_check,
    "run-with-timeout": cmd_run_with_timeout,
    "cancel-run-meta": cmd_cancel_run_meta,
    "mark-stage-void-meta": cmd_mark_stage_void_meta,
    "claude-auth-check-file": cmd_claude_auth_check_file,
    "claude-auth-check-stdin": cmd_claude_auth_check_stdin,
    "codex-auth-check": cmd_codex_auth_check,
    "new-session-id": cmd_new_session_id,
    "claude-turn-json": cmd_claude_turn_json,
    "claude-count-results": cmd_claude_count_results,
    "codex-terminal-counts": cmd_codex_terminal_counts,
    "codex-thread-id": cmd_codex_thread_id,
    "extract-claude-trace": cmd_extract_claude_trace,
    "extract-codex-trace": cmd_extract_codex_trace,
    "claude-hook-deliveries": cmd_claude_hook_deliveries,
    "codex-hook-deliveries": cmd_codex_hook_deliveries,
    "codex-hook-trust": cmd_codex_hook_trust,
    "lock-run-config-create": cmd_lock_run_config_create,
    "lock-run-config-update": cmd_lock_run_config_update,
    "eval-lookup": cmd_eval_lookup,
    "fixture-name": cmd_fixture_name,
    "arm-variable": cmd_arm_variable,
    "install-contract": cmd_install_contract,
    "split-turns": cmd_split_turns,
    "check-session-ids": cmd_check_session_ids,
    "arm-map-update": cmd_arm_map_update,
    "run-meta-init": cmd_run_meta_init,
    "run-meta-set-fixture-base": cmd_run_meta_set_fixture_base,
    "agent-usage": cmd_agent_usage,
    "run-meta-set-usage": cmd_run_meta_set_usage,
    "run-meta-set-isolation": cmd_run_meta_set_isolation,
    "run-meta-finalize": cmd_run_meta_finalize,
}


def main(argv):
    if not argv or argv[0] in ("-h", "--help"):
        sys.stdout.write(USAGE)
        return 0
    command, args = argv[0], argv[1:]
    fn = COMMANDS.get(command)
    if fn is None:
        die("unknown command: %s (see --help)" % command)
    return fn(args)


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", errors="backslashreplace")
    sys.stderr.reconfigure(encoding="utf-8", errors="backslashreplace")
    sys.exit(main(sys.argv[1:]))
