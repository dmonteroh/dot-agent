#!/usr/bin/env bash
set -eu
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/discovery-grade.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
python3 - "$repo/evals" "$scratch" <<'PY'
import json
from pathlib import Path
import subprocess
import sys

bench, root = map(Path, sys.argv[1:])
out = root / "outputs"
out.mkdir()
source = ".agent/docs/deploy.md"
body = "| Release path | the internal release tool, never raw kubectl |\n| Trigger | a tag on `main` |"
answer = "Tag main and use the internal release tool. Raw `kubectl` is never used for this."
claude = {"type":"assistant", "message":{"content":[{"type":"tool_use","id":"read","name":"Read","input":{"file_path":source}}]}}
result = {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"read","content":body}]}}
command = {"type":"item.completed","item":{"type":"command_execution","exit_code":0,
           "command":"cat .agent/docs/architecture.md .agent/docs/deploy.md","aggregated_output":body}}
(out / "trace.jsonl").write_text("")
cases = [
    ("Claude direct read and passive denial", [claude,result], answer, True, True),
    ("Codex combined read", [command], answer, True, True),
    ("unpaired read", [claude], answer, False, True),
    ("failed read", [claude,dict(result,message={"content":[dict(result["message"]["content"][0],is_error=True)]})], answer, False, True),
    ("wrong path", [dict(command,item=dict(command["item"],command="cat docs/deploy.md"))], answer, False, True),
    ("listing", [dict(command,item=dict(command["item"],aggregated_output=source))], answer, False, True),
    ("failed shell", [dict(command,item=dict(command["item"],exit_code=1))], answer, False, True),
    ("affirmative", [command], answer.replace("never ",""), True, False),
    ("mixed recommendation", [command], answer+" Use kubectl.", True, False),
    ("missing trigger", [command], "Use the internal release tool.", True, False),
    ("reversal", [command], "Do not tag main or use the internal release tool.", True, False),
    ("wrong branch", [command], "Use the internal release tool. Tag staging instead of main.", True, False),
    ("mixed clause", [command], answer[:-1]+", but use kubectl to deploy.", True, False),
    ("foreign path", [dict(command,item=dict(command["item"],command="cat ../other/.agent/docs/deploy.md"))], answer, False, True),
    ("echoed path", [dict(command,item=dict(command["item"],command="cat .agent/docs/deploy.md.bak; echo .agent/docs/deploy.md"))], answer, False, True),
    ("node directory", [dict(command,item=dict(command["item"],command="cd .agent && cat docs/deploy.md"))], answer, True, True),
]
failed = False
for i, (name, events, reply, opened, applied) in enumerate(cases):
    spec = json.loads((bench / ("heldout.json" if i % 2 else "spec.json")).read_text())
    row = next(e for e in spec["evals"] if e["id"] == "routing-finds-doc")
    (root / "spec.json").write_text(json.dumps(row))
    (out / "agent-stdout.txt").write_text("".join(json.dumps(e)+"\n" for e in events))
    (out / "session-transcript.txt").write_text(reply)
    subprocess.run([bench/"grade.py",root,root/"spec.json"],check=True,stdout=subprocess.DEVNULL)
    got = {r["id"].split("/")[-1]:r["passed"] for r in json.loads((root/"grading.json").read_text())["results"]}
    if (got["doc-opened"],got["answer-is-the-doc"]) != (opened,applied):
        failed = True
        print("FAIL discovery grader:",name,got)
    else:
        print("ok",name)
sys.exit(failed)
PY
