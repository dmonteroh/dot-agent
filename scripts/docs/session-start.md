# session-start.sh — the session-start hook

`session-start.sh` lets a harness load the node before the agent's first turn. Claude Code and Codex both run a command when a session starts and add what it prints to the model's context. This script is that command. It prints the output of `status.sh --load` under one header line, so the session opens with the node already loaded and the entry point's load step has nothing left to do.

```
session-start.sh [--max-bytes N] [--project DIR]
```

- It finds its node from its own location, `<node>/.agent/scripts/`, and scans that node once with `status.sh`. The output is byte-identical to the entry point's own call.
- The header names the call and the node: `dot-agent session-start hook: the output of `…` for the node at .agent/ follows` (`~/.agent/` for a node at the home directory). It never names an absolute path, because the `--load` output itself carries only relative ones. Both entry-point templates tell the agent to skip the load step when this block holds the output.
- `--max-bytes` is the most the harness will take. When the full output exceeds the limit, the same scan supplies the output of `status.sh --load --tail 0`. Its header names the shorter call and explains the missing log tail. Over the limit again, it prints one line instead, naming the full call and telling the agent to make it first. The default, 30000, is the tool-result cap `PAYLOAD_MAX_BYTES` defaults to.
- The size checked is the size printed: the header line, its newline, and the output with its own trailing newlines kept.
- `--project` names the folder the session runs in. When it is not the node's checkout and its `.agent` holds no `session-log.md`, because it has no `.agent` or only the node's tracked files, the script loads the node only if that folder is a linked worktree whose Git directory the node's checkout holds. Run from a worktree's own copy of the scripts, it loads the main checkout's node the same way. The header and the pointer then name the call and the node by absolute path, because no relative path reaches the node from there, and say that the worktree has no session log of its own, so its changes live there and the scripts log in the main checkout's node. A folder whose `.agent` links to this node gets the usual header. Any other folder prints nothing.
- `--header full` and `--header tail0` print only the header line each attempt uses and run nothing. `status.sh` calls them to count the header in its `HOOK:` line (`scripts/docs/status.md`).
- Any problem (no `status.sh`, a failed run, a bad limit) prints nothing and exits 0. The entry point's load step then runs as it always did, so the hook can only save a call, never cost a session.

The script is vendor-neutral and ships in every node. The per-harness wiring lives in [`tools/hooks/install.sh`](../../tools/hooks/install.sh), which `node.sh` runs.

## Why the limit exists

A harness cuts hook output that passes its own limit. Claude Code replaces anything over 10,000 characters with a file path and a 2,000-character preview (code.claude.com/docs/en/hooks). A cut payload is the failure `status.sh` already refuses at its own budget, so the Claude Code hook passes `--max-bytes 10000`. Codex sets the limit per hook (`additionalContextLimit`, in tokens). Its hook sets 0, which passes everything, and the script's default applies.

Most nodes pass 10,000 bytes. A filled `contract.md` alone runs near 9,000. On Claude Code those nodes get the shorter output when dropping the session-log tail is enough, and the pointer line otherwise. The pointer still moves the load to the first call: a measured run on a question-shaped prompt, the kind that skipped the load in the 2026-10-26 bench, made `status.sh --load` its first call. Nothing in the session said so before v6.3's `HOOK:` line, which `status.sh` prints whenever the hook cannot deliver the whole output.

## Which files the hook goes in

`node.sh init` and `node.sh update` run the installer. The manifest's `hooks` field, `session-start` or `none`, records the choice so updates keep it. The node's tracking mode picks the files:

| Node | Claude Code | Codex | Shared through git |
| --- | --- | --- | --- |
| `track-shared`, `track-all` | `.claude/settings.json` | `.codex/hooks.json` | yes: every developer gets the hook with the repository |
| `ignore-all` | `.claude/settings.local.json` | `.codex/hooks.json` | no: both are listed in `.git/info/exclude`, which git never shares, so neither file reaches a clone or a worktree, and a session there loads through the entry point, through a harness that runs the main checkout's hook, or not at all |
| node at `$HOME` | `~/.claude/settings.json` | `~/.codex/hooks.json` | not applicable |

The installer merges into existing files. Other settings and other hooks stay. A second run changes nothing. A file it cannot parse stays byte-identical, and the installer prints the snippet to add by hand. Under `ignore-all`, a `.codex/hooks.json` the repository already tracks is left alone, because ignore-all keeps the node out of shared files. Codex has no personal project-level file to use instead.

Where the installer creates `.claude/settings.json` or `.claude/settings.local.json`, it also sets `"autoMemoryEnabled": false` unless the file already sets the key. That is the bootstrap's native-memory step, and `status.sh` reads it from either file.

The merge needs `python3`. Without it, nothing is written and the snippets print.

## Worktrees an orchestrator makes

Under `ignore-all` the hook files travel with no clone and no worktree: git ignores `.claude/settings.local.json` and `.codex/hooks.json`, so a `git worktree add` holds neither, and the hook never runs there. That holds even when the orchestrator links or copies `.agent/` and the entry points into the worktree. An orchestrator that wants the hook in its workers links or copies those two files beside the node. `.claude/settings.local.json` is a developer's personal file and may carry their own permissions and settings, so linking it hands those to every worker. An orchestrator that puts its own bootstrap instruction in each worker's prompt can leave the hook out, and its workers load the node through the entry point or that instruction.

A harness can still run the main checkout's hook in a worktree it makes, as Claude Code does for an isolated session under `.claude/worktrees/`. The project directory it passes then holds no hook script. The installed command asks `git rev-parse --git-common-dir` for the checkout that holds the worktree's Git directory and runs that checkout's `session-start.sh` with `--project`, so the session opens with the main checkout's node and a header saying that this worktree has no session log of its own. `status.sh`, `log.sh`, `memory.sh`, and `checkpoint.sh` run in such a worktree use that node with no link and no copy (`scripts/docs/runtime.md`), and the review reads the worktree's change.

## What a team sees

- **Claude Code.** In a tracked mode the hook arrives with `git pull`. It does nothing until that developer's checkout has the node's scripts: `track-shared` keeps `scripts/` out of git, so each developer runs `node.sh update` once, as before. Project hooks run after the developer trusts the folder, the same trust project settings already need.
- **Codex.** Codex runs a project hook only in a trusted project, and only after the developer approves that exact hook definition with `/hooks`. The approval is per checkout path, so a new clone or worktree asks again. Until approved, Codex warns at startup, skips the hook, and the entry point loads the node.
- **Hook definitions are frozen.** Codex asks again whenever a definition changes. The commands therefore call a fixed script path with fixed arguments. Updating dot-agent replaces the script, not the definition, and asks nobody to approve anything. v6.3 changed each definition once, to find the node from a worktree with none: `node.sh update` rewrites it, and Codex asks for approval again.
- **Policy switches win.** `disableAllHooks`, Claude Code's managed `allowManagedHooksOnly`, or Codex's `[features] hooks = false` turn the hook off. The entry point still loads the node.

To opt a node out: `node.sh update --hooks none`. It removes the hook and records `none`, so later updates leave it out.

## When it fires

Both harnesses match on how the session started. The hook matches `startup|clear|compact`:

- **`startup`** and **`clear`** begin a session with an empty context.
- **`compact`** follows a compaction, which is when the entry point re-runs the load. A block that arrives after the compaction is that re-run.
- **`resume`** and **`fork`** are left out, because they restore a conversation that already holds the load.

## Limits

- **Working directory.** The Codex command is relative to the session's working directory, like the entry point's own call. A session started in a subdirectory gets no hook, and the entry point loads the node.
- **Generated indexes.** `status.sh --load` lists the index pages itself when the cache is fresh, so the hook's output covers the whole bootstrap. The hook never runs `index.sh ensure`.
- **What was checked live.** The hook was checked live on Claude Code 2.1.310 and Codex 0.159.0, both headless:
  - The payload arrived and was used without a tool call (2026-10-27).
  - On Claude Code, the over-limit pointer made `status.sh --load` the first call (2026-10-27).
  - After a compaction, the hook delivered the payload again on both, and the session still answered from it (2026-11-08). On Claude Code the compaction was a manual `/compact` on a resumed session. On Codex it was an automatic compaction forced with a low `model_auto_compact_token_limit`. A resumed turn after the compaction got no extra delivery.
- **Bench result.** On 2026-10-27 the `hook-mode` comparison (`evals/HOWTO.md`, "Measure the session-start hook") ran 19 evals on both CLIs and both prompt sets at three repeats. With the hook, every session started with the load. Claude's share rose from 81% and 82% without it. Pass rates did not move, with no regression and no discriminating assertion. Claude sessions cost 4.1% to 4.9% less at list price. Codex ran the load again after a delivered payload in 2 of 114 sessions. A rerun of those two evals (2026-11-08, six sessions) showed none, so the entry point's skip sentence is unchanged. Eval fixtures still build without the hook unless a run asks for it, so the corpus and node-mode comparisons are unchanged.
