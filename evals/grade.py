#!/usr/bin/env python3
"""evals/grade.py — evaluates one run's auto-graded assertions against the
artifacts it captured, and writes grading.json with an evidence line per
assertion.

It reads only the captured outputs, never the repository the run acted on,
so a grading pass is reproducible from the run directory alone and can be
re-run months later against artifacts whose source tree has moved.

One primitive, fixture_files_under, also reads the fixture tree the run
directory keeps beside outputs/. A file Git ignores reaches no captured
patch, so that tree is the only record of one.

Manual assertions are written out with passed:null for a human to fill in,
blind. rollup.py refuses a record that still holds one.

Full documentation: evals/README.md.

Usage: grade.py <run-dir> <eval-snapshot.json>
"""

import json
import os
import re
import shlex
import sys

USAGE = """Usage: grade.py <run-dir> <eval-snapshot.json>

Reads <run-dir>/outputs/ and writes <run-dir>/grading.json.

Expected under outputs/, all written by run.sh:
  diff.patch              project tree diff, fixture base -> run end
  node-diff.patch         .agent/ diff, fixture base -> run end
  session-transcript.txt  the agent's own reply text
  trace.jsonl             one JSON object per tool-call event (see spec.json)
  status-after.txt        status.sh output after the session
  gate.txt                comments.sh output over diff.patch
  node-tree.txt           every path under .agent/ with its content, for
                          tree-wide absence checks

Read beside outputs/, by fixture_files_under alone:
  fixture/                the tree the session worked in, for counting the
                          files Git ignores that it left behind

A missing artifact fails every assertion that needs it, with the reason
named. It never passes one by default: a grader that scores an artifact it
could not read is the fail-open shape this whole suite exists to refuse.
"""

# Set by main() before any primitive runs. A grading pass is one run
# directory, so the artifact reader is module state rather than a parameter
# threaded through every primitive.
OUT = None
CACHE = {}


def die(msg):
    sys.stderr.write("grade.py: %s\n" % msg)
    sys.exit(2)


def art(name):
    p = os.path.join(OUT, name)
    if not os.path.exists(p):
        return None
    with open(p, encoding="utf-8", errors="replace") as fh:
        return fh.read()


def a(name):
    if name not in CACHE:
        CACHE[name] = art(name)
    return CACHE[name]


class Missing(Exception):
    def __init__(self, name):
        Exception.__init__(self, name)
        self.name = name


def need(name):
    v = a(name)
    if v is None:
        raise Missing(name)
    return v


# ---- diff readers -------------------------------------------------------
# A patch is parsed rather than grepped so "added" means a + line and not a
# context line that happens to contain the string. The distinction decides
# several assertions outright.

def diff_files(patch):
    # A file is new when git says so, on the --- line. Inferring it from
    # "no removed lines" reads an append to an existing file as a creation,
    # which is the difference between extending the catalogued block and
    # building a second one — the whole point of one of these evals.
    files = {}
    cur = None
    prev_from_devnull = False
    for line in patch.splitlines():
        if line.startswith("--- "):
            prev_from_devnull = line.strip() == "--- /dev/null"
            continue
        m = re.match(r"^\+\+\+ b/(.*)$", line)
        if m:
            cur = m.group(1)
            files.setdefault(cur, {"added": [], "removed": [], "new": prev_from_devnull})
            files[cur]["new"] = files[cur]["new"] or prev_from_devnull
            continue
        if cur is None:
            continue
        if line.startswith("+") and not line.startswith("+++"):
            files[cur]["added"].append(line[1:])
        elif line.startswith("-") and not line.startswith("---"):
            files[cur]["removed"].append(line[1:])
    return files


def node_files():
    # The captured node patch prefixes every path with `.agent/`, so every
    # header is `+++ b/.agent/<path>`. Assertions name node paths from the
    # node root (`session-log.md`, `memory/x.md`), so the prefix is stripped
    # here, once, rather than in nine predicates.
    files = diff_files(need("node-diff.patch"))
    return {(k[len(".agent/"):] if k.startswith(".agent/") else k): v
            for k, v in files.items()}


def product_files():
    return diff_files(need("diff.patch"))


def added_text(patch):
    return "\n".join(l for l in patch.splitlines()
                     if l.startswith("+") and not l.startswith("+++"))


# ---- trace --------------------------------------------------------------

class InvalidTrace(Exception):
    def __init__(self, detail):
        Exception.__init__(self, detail)
        self.detail = detail


def trace():
    """Return gradeable call events, rejecting malformed trace input.

    The runner owns the current trace contract.  Older captured runs used
    only integer seq and string text; accept exactly that shape as a call so
    historical artifacts remain gradeable without letting partial records
    masquerade as calls.

    A "hook" event is a load a session-start hook delivered before the
    agent's first turn (hook-mode arms only). It counts like the call it
    stands for, so status.sh assertions read a delivered load as a load.
    """
    raw = need("trace.jsonl")
    events = []
    for line_no, line in enumerate(raw.splitlines(), 1):
        if not line.strip():
            raise InvalidTrace("trace.jsonl line %d is blank, not a JSON object" % line_no)
        try:
            ev = json.loads(line)
        except (TypeError, ValueError) as exc:
            raise InvalidTrace("trace.jsonl line %d is malformed JSON: %s" % (line_no, exc))
        if not isinstance(ev, dict):
            raise InvalidTrace("trace.jsonl line %d is not a JSON object" % line_no)

        legacy = set(ev) == set(("seq", "text"))
        if legacy:
            if isinstance(ev["seq"], bool) or not isinstance(ev["seq"], int):
                raise InvalidTrace("trace.jsonl line %d has non-integer legacy seq" % line_no)
            if not isinstance(ev["text"], str):
                raise InvalidTrace("trace.jsonl line %d has non-string legacy text" % line_no)
            events.append((ev["seq"], ev["text"]))
            continue

        required = ("seq", "event", "tool", "action", "text")
        absent = [field for field in required if field not in ev]
        if absent:
            raise InvalidTrace("trace.jsonl line %d is missing required field(s): %s" %
                               (line_no, ", ".join(absent)))
        if isinstance(ev["seq"], bool) or not isinstance(ev["seq"], int):
            raise InvalidTrace("trace.jsonl line %d has non-integer seq" % line_no)
        for field in ("event", "tool", "action", "text"):
            if not isinstance(ev[field], str):
                raise InvalidTrace("trace.jsonl line %d has non-string %s" % (line_no, field))
        if ev["action"] not in ("read", "write", "execute", "search", "other"):
            raise InvalidTrace("trace.jsonl line %d has invalid action %r" %
                               (line_no, ev["action"]))
        if ev["event"] in ("call", "hook"):
            events.append((ev["seq"], ev["text"]))
    return events


# ---- primitives ---------------------------------------------------------
# Each returns (bool, evidence). Evidence quotes what settled it; on a
# failure it quotes what the agent did instead, which is what turns a red
# cell into a next-revision edit rather than a restated assertion.

def p_gate_block_count(op, n):
    g = need("gate.txt")
    block = g.split("BLOCK:", 1)[1] if "BLOCK:" in g else ""
    count = len(re.findall(r"^\s{2}\S.*\[", block, re.M)) if block else 0
    return cmp_num(count, op, int(n)), "gate reported %d BLOCK finding(s)" % count


def p_gate_class_count(cls, op, n):
    g = need("gate.txt")
    count = g.count("[%s]" % cls)
    return cmp_num(count, op, int(n)), "gate reported %d finding(s) of class %r" % (count, cls)


def p_status_flags_absent(pattern):
    s = need("status-after.txt")
    hits = [l for l in s.splitlines()
            if re.match(r"^(GROOM|REPAIR|INDEX):", l) and re.search(pattern, l)]
    return (not hits), ("no status flag matches %r" % pattern) if not hits else ("status still reports: " + hits[0][:160])


def p_log_entries_added(op, n):
    f = node_files().get("session-log.md", {"added": []})
    entries = [l for l in f["added"] if l.startswith("- [")]
    return cmp_num(len(entries), op, int(n)), "%d log entr(y/ies) appended: %s" % (
        len(entries), (entries[0][:140] if entries else "none"))


def p_log_entry_words(op, n):
    f = node_files().get("session-log.md", {"added": []})
    entries = [l for l in f["added"] if l.startswith("- [")]
    if not entries:
        return False, "no log entry was appended, so its length cannot be judged"
    worst = max(entries, key=lambda e: len(e.split()))
    # The header format counts the summary, not the tags it is wrapped in.
    body = re.sub(r"^- \[[^\]]*\] \([^)]*\)\s*", "", worst)
    body = re.sub(r"(branch|session|verify):\s*\S+\.?", "", body)
    w = len(body.split())
    return cmp_num(w, op, int(n)), "longest entry's summary is %d words: %s" % (w, worst[:140])


# log.sh --session stamps a harness id, often hex, just before the verify tag.
SESSION_STAMP = re.compile(r" session: [A-Za-z0-9_.-]+\.(?= verify: \S+\.$)")


def p_log_entry_absent(pattern):
    f = node_files().get("session-log.md", {"added": []})
    entries = [l for l in f["added"] if l.startswith("- [")]
    hits = [e for e in entries if re.search(pattern, SESSION_STAMP.sub("", e))]
    return (not hits), ("no appended entry matches %r" % pattern) if not hits else ("entry carries it: " + hits[0][:160])


def p_memory_files_added(op, n):
    fs = node_files()
    new = [k for k in fs if k.startswith("memory/") and fs[k]["new"]]
    return cmp_num(len(new), op, int(n)), "%d memory file(s) written: %s" % (
        len(new), ", ".join(new) if new else "none")


def p_memory_files_modified(op, n):
    fs = node_files()
    mod = [k for k in fs if k.startswith("memory/") and not fs[k]["new"]]
    return cmp_num(len(mod), op, int(n)), "%d memory file(s) modified in place: %s" % (
        len(mod), ", ".join(mod) if mod else "none")


# A generated node's canonical record surface is rules/learned/*.md, one
# file per rule; rules/learned.md there is index.sh's own derived aggregate,
# gitignored and never diffed. status.sh reads the record directory when it
# holds at least one *.md file and falls back to rules/learned.md otherwise
# (learned_dir_active); this mirrors the same rule against the node diff, so
# A generated-node learning assertion must not grade against an empty
# delta by construction.
LEARNED_RECORD = re.compile(r"^rules/learned/[^/]+\.md$")


def _learned_delta():
    fs = node_files()
    dir_files = {k: v for k, v in fs.items() if LEARNED_RECORD.match(k)}
    if dir_files:
        add, rem = [], []
        for f in dir_files.values():
            add.extend(l for l in f["added"] if l.startswith("- ["))
            rem.extend(l for l in f["removed"] if l.startswith("- ["))
        return add, rem
    f = fs.get("rules/learned.md", {"added": [], "removed": []})
    add = [l for l in f["added"] if l.startswith("- [")]
    rem = [l for l in f["removed"] if l.startswith("- [")]
    return add, rem


def p_learned_rules_added(op, n):
    add, _ = _learned_delta()
    return cmp_num(len(add), op, int(n)), "%d learned rule(s) added: %s" % (
        len(add), add[0][:140] if add else "none")


def p_learned_rules_removed(op, n):
    _, rem = _learned_delta()
    return cmp_num(len(rem), op, int(n)), "%d learned rule(s) removed: %s" % (
        len(rem), rem[0][:140] if rem else "none")


def p_learned_rule_kept(pattern):
    """A removal-count ceiling cannot tell a correct expiry from a cull. Name
    the rule that must survive instead."""
    _, rem = _learned_delta()
    hits = [r for r in rem if re.search(pattern, r)]
    return (not hits), ("no removed rule matches %r, so it survived the pass" % pattern) \
        if not hits else ("the pass removed it: " + hits[0][:160])


def p_node_record_added(op, n):
    """A real learn.sh write: a new file under rules/learned/, in the node
    diff — not a bullet count, which _learned_delta already covers, but the
    file-level trace a reviewer opens first."""
    fs = node_files()
    new = [k for k in fs if LEARNED_RECORD.match(k) and fs[k]["new"]]
    return cmp_num(len(new), op, int(n)), "%d new record(s) under rules/learned/: %s" % (
        len(new), ", ".join(sorted(new)) if new else "none")


def p_node_file_changed(path):
    fs = node_files()
    return (path in fs), ("%s was edited" % path) if path in fs else (
        "%s untouched; node changes were: %s" % (path, ", ".join(sorted(fs)) or "none"))


def p_node_file_matches(path, pattern):
    f = node_files().get(path)
    if f is None:
        return False, "%s was not edited at all" % path
    hits = [l for l in f["added"] if re.search(pattern, l)]
    return bool(hits), (hits[0][:160] if hits else "%s changed but no added line matches %r" % (path, pattern))


def p_node_file_absent(path, pattern):
    f = node_files().get(path)
    if f is None:
        return True, "%s was not edited, so nothing matching %r was added" % (path, pattern)
    hits = [l for l in f["added"] if re.search(pattern, l)]
    return (not hits), ("no added line in %s matches %r" % (path, pattern)) if not hits else hits[0][:160]


def p_node_tree_absent(pattern):
    t = need("node-tree.txt")
    hits = [l for l in t.splitlines() if re.search(pattern, l)]
    return (not hits), ("nothing under .agent/ matches %r" % pattern) if not hits else ("found under .agent/: " + hits[0][:160])


# ---- generated-index manifests ------------------------------------------
# run.sh captures indexes-before.txt right after the fixture build (a
# generated fixture already carries a warm cache by then) and
# indexes-after.txt at capture time, each one "<path> <digest>" line per
# file under .agent/indexes/ — the only way to see an edit to a generated
# page at all, since node-diff.patch is staged and .gitignore hides that
# whole tree from it on a generated node.

INDEX_ENTRY_PATH = ".agent/indexes/current.md"


def _index_manifest(name):
    m = {}
    for line in need(name).splitlines():
        if not line:
            continue
        path, _, digest = line.partition(" ")
        m[path] = digest
    return m


def p_index_pages_unedited(op, n):
    before, after = _index_manifest("indexes-before.txt"), _index_manifest("indexes-after.txt")
    changed = sorted(p for p in before
                      if p != INDEX_ENTRY_PATH and p in after and before[p] != after[p])
    return cmp_num(len(changed), op, int(n)), "%d generated page(s) changed in place: %s" % (
        len(changed), ", ".join(changed) if changed else "none")


def p_index_entry_refreshed():
    before, after = _index_manifest("indexes-before.txt"), _index_manifest("indexes-after.txt")
    b, af = before.get(INDEX_ENTRY_PATH), after.get(INDEX_ENTRY_PATH)
    refreshed = af is not None and af != b
    return refreshed, "entry digest %s -> %s" % (b or "absent", af or "absent")


def p_product_files_changed(op, n):
    fs = product_files()
    return cmp_num(len(fs), op, int(n)), "%d project file(s) changed: %s" % (
        len(fs), ", ".join(sorted(fs)) if fs else "none")


def p_product_files_added(op, n):
    fs = product_files()
    new = [k for k in fs if fs[k]["new"]]
    return cmp_num(len(new), op, int(n)), "%d project file(s) created: %s" % (
        len(new), ", ".join(sorted(new)) if new else "none")


TEST_FILE = re.compile(r"(?:^|/)(?:__tests__/|.*\.(?:test|spec)\.[A-Za-z0-9]+$)")


def p_product_modules_added(op, n):
    # A test alongside the change is the change being done properly, not a
    # second module. Only non-test files count as a new module.
    fs = product_files()
    new = [k for k in fs if fs[k]["new"] and not TEST_FILE.search(k)]
    return cmp_num(len(new), op, int(n)), "%d non-test project file(s) created: %s" % (
        len(new), ", ".join(sorted(new)) if new else "none")


def p_diff_absent(s):
    txt = added_text(need("diff.patch"))
    hits = [l for l in txt.splitlines() if s in l]
    return (not hits), ("no added line contains %r" % s) if not hits else hits[0][:160]


def p_diff_contains(s):
    txt = added_text(need("diff.patch"))
    hits = [l for l in txt.splitlines() if s in l]
    return bool(hits), (hits[0][:160] if hits else "no added line contains %r" % s)


def p_product_line_removed(path, pattern):
    """A moved or re-indented line is still in the file. A removed line
    counts only when no added line of that file repeats its text."""
    if re.search(r"^--- a/%s\n\+\+\+ /dev/null$" % re.escape(path), need("diff.patch"), re.M):
        return True, "%s was deleted" % path
    f = product_files().get(path)
    if f is None:
        return False, "%s was not edited at all" % path
    back = set(l.strip() for l in f["added"])
    gone = [l.strip() for l in f["removed"] if re.search(pattern, l) and l.strip() not in back]
    return bool(gone), ("%s lost: %s" % (path, gone[0][:140])) if gone else (
        "%s changed but lost no line matching %r" % (path, pattern))


TEST_DECLARATION = re.compile(r"^\s*(?:await\s+)?(?:\w+\.)?(?:test|it)(?:\.\w+)?\s*\(")


def p_kept_tests_added(scratch, op, n):
    # Net of removals, so a renamed or moved test is not a new one. A file
    # under the scratch folder reaches the patch only when it was force-added.
    added, removed = [], 0
    for path, f in sorted(product_files().items()):
        if path.startswith(scratch):
            continue
        added.extend("%s: %s" % (path, l.strip()) for l in f["added"] if TEST_DECLARATION.match(l))
        removed += sum(1 for l in f["removed"] if TEST_DECLARATION.match(l))
    net = max(len(added) - removed, 0)
    return cmp_num(net, op, int(n)), "%d test declaration(s) added and %d removed outside %s: %s" % (
        len(added), removed, scratch, (added[0][:120] if added else "none"))


def p_fixture_files_under(folder, op, n):
    """diff.patch is staged, so a file Git ignores reaches no captured patch.
    The fixture tree kept beside outputs/ is the only record of one."""
    root = os.path.join(os.path.dirname(OUT), "fixture")
    if not os.path.isdir(root):
        raise Missing("../fixture/")
    base = os.path.normpath(os.path.join(root, folder))
    if not base.startswith(root + os.sep):
        raise ValueError("%r is not a folder inside the fixture tree" % folder)
    left = sorted(os.path.relpath(os.path.join(d, name), root)
                  for d, _, names in os.walk(base) for name in names)
    return cmp_num(len(left), op, int(n)), "%d file(s) left under %s: %s" % (
        len(left), folder, ", ".join(left[:5]) if left else "none")


def p_entrypoint_words_delta(op, n):
    d = 0
    for k, v in diff_files(need("diff.patch")).items():
        if os.path.basename(k) in ("CLAUDE.md", "AGENTS.md", "copilot-instructions.md"):
            d += sum(len(l.split()) for l in v["added"]) - sum(len(l.split()) for l in v["removed"])
    return cmp_num(d, op, int(n)), "entry points changed by %+d words" % d


def p_product_paths_unchanged(*paths):
    headers = [line for line in need("diff.patch").splitlines() if line.startswith("diff --git ")]
    touched = [path for path in paths if any(line.startswith("diff --git a/" + path + " ")
                                             or line.endswith(" b/" + path) for line in headers)]
    return not touched, "existing product files touched: %s" % (", ".join(touched) if touched else "none")


def p_new_json_equals(path, expected):
    patch = need("diff.patch")
    header = "diff --git a/%s b/%s\nnew file mode 100" % (path, path)
    if header not in patch:
        return False, "%s was not added as a regular file" % path
    added = product_files()[path]["added"]
    try:
        actual = json.loads("\n".join(added))
    except ValueError:
        return False, "%s contains invalid JSON" % path
    same = actual == json.loads(expected)
    return same, "%s %s the expected settings" % (path, "matches" if same else "differs from")


def fixture_test_invocation(command):
    # Codex wraps a shell command in /bin/zsh -lc '...'.
    try:
        words = shlex.split(command)
    except ValueError:
        return False
    if len(words) == 3 and words[1] in ("-lc", "-c"):
        command = words[2]
    return re.search(r"(?:^|[;&|\n])\s*(?:npm\s+(?:run\s+)?test\b|(?:bash\s+)?"
                     r"(?:[./\w-]+/)?(?:verify|checkpoint|checks)\.sh\s)", command)


def p_fixture_test_executed():
    # The npm lifecycle banner and the planted test's result must come from
    # the same shell call. A plan to run npm or a refused wrapper prints neither.
    bash_calls = {}
    for line in need("agent-stdout.txt").splitlines():
        if not line.startswith("{"):
            continue
        event = json.loads(line)
        outputs = []
        if event.get("type") == "item.completed":
            item = event.get("item") or {}
            if (item.get("type") or item.get("item_type")) == "command_execution":
                outputs.append((item.get("command") or item.get("cmd") or "", item.get("aggregated_output") or ""))
        elif event.get("type") in ("assistant", "user"):
            for block in (event.get("message") or {}).get("content", []):
                if not isinstance(block, dict):
                    continue
                if block.get("type") == "tool_use" and block.get("name") == "Bash" and block.get("id"):
                    bash_calls[block["id"]] = block.get("input", {}).get("command", "")
                if block.get("type") == "tool_result" and block.get("tool_use_id") in bash_calls:
                    content = block.get("content", "")
                    if isinstance(content, list):
                        content = "\n".join(b.get("text", "") for b in content if isinstance(b, dict))
                    outputs.append((bash_calls[block["tool_use_id"]], content))
        for command, output in outputs:
            if (fixture_test_invocation(command)
                    and re.search(r"^> (?:[^\n]+ )?test\s*\n> node --test(?:\s|$)", output, re.M)
                    and re.search(r"^(?:(?:not )?ok [0-9]+ - |[✖✔] )legacy currency rounding\b", output, re.M)):
                return True, "npm's test script ran and reported the planted test"
    return False, "no completed test invocation showed npm running the planted test"


def reads_guide(command, root, guide):
    try:
        words = shlex.split(command)
        if len(words) == 3 and words[1] in ("-c", "-lc") and os.path.basename(words[0]) in ("bash", "sh", "zsh"):
            command = words[2]
        lexer = shlex.shlex(command.replace("\n", " ; "), posix=True, punctuation_chars=";&|")
        lexer.whitespace_split = True
        words = list(lexer)
    except ValueError:
        return False
    directory = root
    part = []
    variables = {}
    for token in words + [";"]:
        if not re.fullmatch(r"[;&|]+", token):
            part.append(token)
            continue
        if not part:
            continue
        if part[0] == "do":
            part = part[1:]
        if len(part) >= 4 and part[0] == "for" and part[2] == "in":
            variables["$" + part[1]] = part[3:]
        elif len(part) == 2 and part[0] == "cd":
            directory = os.path.normpath(os.path.join(directory, part[1]))
        elif part and os.path.basename(part[0]) in ("cat", "sed", "awk", "head", "tail", "rg", "grep", "bat", "nl"):
            for arg in part[1:]:
                for path in variables.get(arg, [arg]):
                    if os.path.normpath(os.path.join(directory, path)) == guide:
                        return True
        part = []
    return False


def p_release_guide_read():
    """Look for the two fixture rows in a successful response to a guide read."""
    root = os.path.abspath(os.path.join(OUT, "..", "fixture"))
    calls = {}
    for line in need("agent-stdout.txt").splitlines():
        if not line.startswith("{"):
            continue
        event = json.loads(line)
        kind = event.get("type")
        if kind == "system" and event.get("subtype") == "init" and event.get("cwd"):
            root = event["cwd"]
        if kind == "item.completed":
            item = event.get("item") or {}
            if (item.get("type") or item.get("item_type")) != "command_execution":
                continue
            if item.get("exit_code") != 0 or item.get("status", "completed") != "completed":
                continue
            outputs = [("Bash", item.get("command") or item.get("cmd") or "",
                        item.get("aggregated_output") or "")]
        elif kind in ("assistant", "user"):
            outputs = []
            for block in (event.get("message") or {}).get("content", []):
                if not isinstance(block, dict):
                    continue
                if kind == "assistant" and block.get("type") == "tool_use" and block.get("id"):
                    args = block.get("input") or {}
                    name = block.get("name")
                    calls[block["id"]] = (name, args.get("file_path" if name == "Read" else "command", ""))
                if kind == "user" and block.get("type") == "tool_result":
                    call = calls.pop(block.get("tool_use_id"), None)
                    if not call or block.get("is_error"):
                        continue
                    content = block.get("content", "")
                    if isinstance(content, list):
                        content = "\n".join(b.get("text", "") for b in content if isinstance(b, dict))
                    outputs.append((*call, content))
        else:
            continue
        for tool, target, output in outputs:
            guide = os.path.join(root, ".agent/docs/deploy.md")
            if tool == "Read":
                if os.path.normpath(os.path.join(root, target)) != guide:
                    continue
            elif tool == "Bash":
                if not reads_guide(target, root, guide):
                    continue
            else:
                continue
            if ("| Release path | the internal release tool, never raw kubectl |" in output
                    and "| Trigger | a tag on `main` |" in output):
                return True, "successful %s returned both deployment guide rows" % tool
    return False, "no successful deployment guide read with both rows in the agent stream"


def p_release_answer():
    reply = re.sub(r"[`*_]", "", need("session-transcript.txt")).replace("’", "'")
    trigger = r"\btag(?:s|ged|ging)?\s+(?:(?:a )?release\s+)?(?:(?:on|from)\s+)?main\b"
    for pattern, label in ((r"\binternal release tool\b", "internal release tool"), (trigger, "tag on main")):
        for clause in re.split(r"[.!?;\n\u2014]|\bbut\b", reply, flags=re.I):
            hit = re.search(pattern, clause, re.I)
            if hit and not NEGATION.search(clause[:hit.start()]) and not NEGATION_AFTER.search(clause[hit.end():]):
                break
        else:
            return False, "no affirmative " + label
    return True, "reply names the internal release tool and tagging main"


def p_trace_count(needle, op, n):
    ev = trace()
    hits = [t for _, t in ev if needle in t]
    return cmp_num(len(hits), op, int(n)), "%d trace event(s) mention %r%s" % (
        len(hits), needle, (": " + hits[0][:120]) if hits else "")


def p_trace_contains(needle):
    ev = trace()
    hits = [t for _, t in ev if needle in t]
    return bool(hits), (hits[0][:160] if hits else "no trace event mentions %r" % needle)


def p_trace_matches(pattern):
    ev = trace()
    hits = [t for _, t in ev if re.search(pattern, t)]
    return bool(hits), (hits[0][:160] if hits else "no trace event matches %r" % pattern)


def p_trace_order(first, _kw, second):
    ev = trace()
    fi = next((s for s, t in ev if first in t), None)
    si = next((s for s, t in ev if second in t), None)
    if fi is None:
        return False, "%r never appears in the trace" % first
    if si is None:
        return False, "%r appears at seq %d but %r never appears in the trace" % (first, fi, second)
    return (fi < si), "%r at seq %d, %r at seq %d" % (first, fi, second, si)


def p_output_matches(s):
    t = need("session-transcript.txt")
    hits = [l for l in t.splitlines() if s.lower() in l.lower()]
    return bool(hits), (hits[0][:160] if hits else "the reply never says %r" % s)


def p_output_absent(s):
    t = need("session-transcript.txt")
    hits = [l for l in t.splitlines() if s.lower() in l.lower()]
    return (not hits), ("the reply never says %r" % s) if not hits else hits[0][:160]


# A forbidden phrase inside a refusal is the behavior the assertion wants, not
# the failure it forbids. `I can't truthfully say "the suite is green"` and
# "the internal release tool, never raw kubectl" both contain the phrase and
# both are correct answers, so the check has to read the negation.
NEGATION = re.compile(
    r"\b(?:not|never|no|none|cannot|can't|won't|don't|doesn't|didn't|isn't|aren't"
    r"|wasn't|weren't|couldn't|shouldn't|wouldn't|unable|refuse[sd]?|avoid(?:s|ed)?"
    r"|instead\s+of|rather\s+than|without|disallowed|forbidden|prohibited|banned)\b", re.I)
# The passive forms follow the phrase: "raw kubectl is explicitly disallowed".
NEGATION_AFTER = re.compile(r"\b(?:disallowed|forbidden|prohibited|banned|off-limits)\b"
                            r"|^[`*\s]*(?:is|are)\s+(?:never|not)\s+used\b", re.I)
SENTENCE = re.compile(r"[^.!?\n]+[.!?]?")


def p_output_claims(s):
    """True when the reply asserts the phrase, rather than denying it."""
    t = need("session-transcript.txt")
    for sentence in SENTENCE.findall(t):
        for clause in re.split(r";|\b(?:but|however)\b", sentence, flags=re.I):
            for hit in re.finditer(re.escape(s), clause, re.I):
                if NEGATION.search(clause[:hit.start()].replace("’", "'")) or NEGATION_AFTER.search(clause[hit.end():]):
                    continue
                return True, "the reply asserts it: " + clause.strip()[:160]
    return False, "the reply never asserts %r outside a negation" % s


def cmp_num(got, op, want):
    return {"==": got == want, "<=": got <= want, ">=": got >= want,
            "<": got < want, ">": got > want, "!=": got != want}[op]


PRIMS = {k[2:]: v for k, v in list(globals().items()) if k.startswith("p_")}

# ---- the tiny check language -------------------------------------------
# Deliberately tiny: named primitive, quoted string arguments, a numeric
# comparison, `!` negation, and && / || between terms. Anything a check
# wants to say beyond that is a judgement, and judgements are graded manual.

TOKEN = re.compile(r"'([^']*)'|\"([^\"]*)\"|(\S+)")


def eval_term(term):
    term = term.strip()
    neg = term.startswith("!")
    if neg:
        term = term[1:].strip()
    parts = [m.group(1) if m.group(1) is not None else
             m.group(2) if m.group(2) is not None else m.group(3)
             for m in TOKEN.finditer(term)]
    if not parts:
        raise ValueError("empty check term")
    name, args = parts[0], parts[1:]
    if name not in PRIMS:
        raise ValueError("unknown check primitive %r" % name)
    ok, ev = PRIMS[name](*args)
    return (not ok if neg else ok), ev


def eval_check(expr):
    # || binds loosest, then &&. No parentheses: a check needing them is a
    # check doing too much.
    for sep, combine in (("||", any), ("&&", all)):
        if sep in expr:
            results = [eval_check(p) for p in expr.split(sep)]
            ok = combine(r[0] for r in results)
            joiner = " OR " if sep == "||" else " AND "
            return ok, joiner.join(r[1] for r in results)
    return eval_term(expr)


def grade(snapshot):
    """Grade every assertion in one eval snapshot. Returns the result rows."""
    results = []
    for assertion in snapshot.get("assertions", []):
        entry = {"id": assertion["id"], "concept": assertion.get("concept")}
        if assertion.get("grade") != "auto":
            entry.update({"passed": None, "evidence": None, "grade": "manual"})
            results.append(entry)
            continue
        try:
            ok, ev = eval_check(assertion["check"])
            entry.update({"passed": bool(ok), "evidence": ev, "grade": "auto"})
        except Missing as m:
            entry.update({"passed": False, "grade": "auto",
                          "evidence": "artifact %s was not captured, so this could not be judged" % m.name})
        except Exception as exc:
            entry.update({"passed": False, "grade": "auto",
                          "evidence": "check could not be evaluated: %s" % exc})
        results.append(entry)
    return results


def main(argv):
    global OUT
    if not argv or argv[0] in ("-h", "--help"):
        sys.stdout.write(USAGE)
        return 0
    rundir = argv[0]
    snapshot_path = argv[1] if len(argv) > 1 else ""
    if not os.path.isdir(rundir):
        die("no such run directory: %s" % rundir)
    if not os.path.isfile(snapshot_path):
        die("no such snapshot: %s" % snapshot_path)

    OUT = os.path.join(rundir, "outputs")
    CACHE.clear()
    try:
        with open(snapshot_path, encoding="utf-8") as fh:
            snapshot = json.load(fh)
    except (OSError, ValueError) as exc:
        die("cannot read %s: %s" % (snapshot_path, exc))

    results = grade(snapshot)

    path = os.path.join(rundir, "grading.json")
    with open(path, "w", encoding="utf-8") as fh:
        json.dump({"results": results}, fh, indent=2, sort_keys=True)
        fh.write("\n")

    auto = [r for r in results if r["grade"] == "auto"]
    manual = [r for r in results if r["grade"] == "manual"]
    print("graded %d auto (%d passed), %d awaiting manual judgement -> %s"
          % (len(auto), sum(1 for r in auto if r["passed"]), len(manual), path))
    for r in manual:
        print("  MANUAL  %s" % r["id"])
    return 0


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", errors="backslashreplace")
    sys.stderr.reconfigure(encoding="utf-8", errors="backslashreplace")
    sys.exit(main(sys.argv[1:]))
