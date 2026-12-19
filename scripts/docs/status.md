# status.sh — the status check

Runs as the entry point's first step, on the load path rather than at the end of a session. It prints one line per finding, then the recent session-log entries. Grooming rides the load path because routine end-of-task checks breed fatigue and agent-claimed compliance can be phantom. This checks artifacts, not claims.

```
Usage: status.sh [--load] [--tail <n>] [--format tsv] [root]    # root defaults to .
```

## What it reports

| Prefix | Meaning |
|---|---|
| `GROOM:` | a file crossed its grooming threshold |
| `REPAIR:` | a canonical file is missing, lost its manifest, or a bootstrap step was never completed |
| `INDEX:` | a `docs/` file and the routing table disagree |
| `CLONE:` | this clone of a `track-shared` node has not written `memory.md` or `session-log.md` yet. The writers create them on first use, so nothing is wrong |
| `TOOLS:` | environment availability — advisory, not actionable |
| `LOAD:` | what the always-loaded set costs, in words — an advisory measurement printed every run, deliberately without a threshold |
| `PAYLOAD:` | the exact bytes `--load` writes, every line of its output included, against `PAYLOAD_MAX_BYTES` |
| `HOOK:` | the session-start hook cannot deliver this output whole: the bytes over `HOOK_MAX_BYTES`, what the hook delivers instead, and the two levers that shrink it |

No finding prints on pass. The recent entries and the `CLONE:`, `LOAD:`, `PAYLOAD:`, and `HOOK:` lines are information, not flags. The log tail prints last, under a `==== .agent/session-log.md, newest <n> entries ====` marker. `--tail <n>` prints `n` entries for one run in place of `TAIL_LINES`, and `--tail 0` prints none. **No finding reaches the exit status**, which is 0 for every node the check can read: this is information on the load path, not a completion gate. The one non-zero exit is a usage error — a root holding no `.agent/` — which is not a finding about a node and must never be reported as one. A linked worktree whose `.agent` has no `session-log.md` reports the main checkout's node instead, under a `WORKTREE:` line naming it, and never asks to repair files that live there (`scripts/docs/runtime.md`). The entry point requires repair before relying on affected context. Checkpoint policy determines whether advisory maintenance blocks completion.

## Structured findings

`--format tsv` prints findings only, one per line as `severity<TAB>CODE<TAB>PATH<TAB>MESSAGE`. Tabs, carriage returns, and newlines inside fields are escaped as `\t`, `\r`, and `\n`. Recent log entries and the informational `LOAD:`, `PAYLOAD:`, and `HOOK:` measurements are omitted. Codes are stable identifiers emitted by the check that owns each finding. Consumers do not need to parse the compatible human text. `--format tsv` refuses `--load` because file payloads are not findings.

Canonical-state faults, routing defects, unsafe load state, and migration state use severity `block`. Pure size/volume grooming uses `advisory`. Environment tool availability and flavor remain informational `TOOLS:` lines in default text and are omitted from findings-only TSV. The format does not change historical exit semantics: a readable node exits 0 even when blocking findings are present, and usage or invocation errors exit 1.

## Thresholds

Direct writers do not refuse writes for size. Strict checkpoint policy blocks completion on advisory size findings. Every number is either a derivation from another stated value or an explicit chosen default.

| Key | Default | Where the number comes from |
|---|---|---|
| `LOG_MAX_ENTRIES` | 120 | chosen default |
| `LOG_MAX_WORDS` | 5000 | chosen default — the log is read as a tail every session, so it is groomed as a working file and archived, not grown |
| `LOG_ENTRY_MAX_WORDS` | 50 | the header contract's ≤25-word format with 2× grace |
| `MEMORY_MAX_WORDS` | 300 | chosen default, set well above one fact's natural size, so a flag reads as "probably more than one fact" |
| `MEMORY_MAX_ENTRIES` | 100 | chosen default — grooming regulates the index, the cap does not |
| `LEARNED_MAX_RULES` | 60 | chosen default |
| `LEARNED_MAX_WORDS` | 2400 | the 60-rule ceiling × the file's own ~40-word entry target, so it fires first when entries bloat past that target |
| `DOCS_MAX_WORDS` | 2000 | chosen default |
| `ENTRYPOINT_MAX_WORDS` | 800 | the 6.3 template's ~397-word body, ~400 once filled, with 2× grace. The template grew from ~264 words after the v6.3 bench measured Claude loading the node first in 77–78% of sessions under the short text and 91–96% under this one |
| `TAIL_LINES` | 3 | chosen default for recent outcomes. Use `--tail 25` for more history |
| `HOOK_MAX_BYTES` | 10000 | the `--max-bytes` the Claude Code hook passes (`tools/hooks/install.sh`), which is that harness's 10,000-character hook output limit; the Codex hook passes everything. `test.sh` pins the two to the same number |
| `MEMORY_INDEX_BYTES` | 5000 | half of `HOOK_MAX_BYTES`, so `memory.md` leaves the other half of the hook's output for `purpose.md`, the findings, and the index pages. The limit is measured and the half is a chosen split. Unpinned, it follows a pinned `HOOK_MAX_BYTES` |
| `PAYLOAD_MAX_BYTES` | 30000 | the harness's tool-result cap — "about 30 KB on Claude Code, measured" (see `--load` below and `operating-model.md`) — not a chosen headroom figure |
| `PROBE_TOOLS` | `rg fd jq gh python3 curl tree` | the tools a session is expected to have |

`learned.md` is always-loaded and has no disclosure tier, so every word of it is paid on every session — which is why it carries both a rule count and a word trigger.

## `--load`

`status.sh --load` prints the findings, then the always-loaded set, then the session-log tail. The files come before the tail so a reader that cuts the output short, a harness or an agent's own `head -c`, keeps the binding files and loses the oldest-first history instead. Each file prints under a `==== <path> ====` marker naming it, in the entry point's order.

In manual mode (`indexes: manual`, the default) the set is `rules/learned.md`, `rules/contract.md`, `purpose.md`, `memory.md`. In generated mode (`indexes: generated`) it is `purpose.md` and `memory.md` only, and rule bodies arrive as index pages. Find area docs with `docs.sh route --query` in both modes. `--load` runs `index.sh check` and decides what precedes the two files:

- On `FRESH`, it prints only the entry file’s rule-page `READ:` lines under one line telling the session to open every page listed. The session then needs no separate `index.sh` call.
- Otherwise (`STALE`, no cache, no `git`), it prints one line and still writes nothing. The line tells the session to run `index.sh ensure` and open the file that prints, then read its rule pages. It tells a subagent to leave `ensure` alone and read `.agent/rules/` and `.agent/docs/architecture.md` directly this session. A cache goes stale whenever a rule or a routed doc changes after the last checkpoint, so a top-level session that only read around it would work without the index pages until its own checkpoint.

The entry point's bootstrap is then one tool call instead of several, and the session reads the mode's files from that output rather than opening them again. The printed set must fit the harness's tool-result cap (about 30 KB on Claude Code, measured).

`--load` writes nothing, under the node or anywhere else. It reads and prints, so a worker can run it in any checkout, sandbox, or virtual machine, including a read-only copy of the node. `check` writes nothing either, which is why the bootstrap calls it and not `ensure` (`scripts/docs/index.md`). `scripts/tests/skills-index-v63.sh` compares the whole tree before and after `--load` in both index modes and runs `--load` again on a read-only copy. `scripts/tests/load-v63.sh` repeats the comparison on a fresh and a stale cache.

The cap is enforced, not just watched. Every run prints a `PAYLOAD:` line giving the exact bytes `--load` writes: findings, `LOAD:`, the `PAYLOAD:` line itself, `HOOK:`, the index lines, every file with its marker, and the log tail. Its breakdown names the parts, `notes` for every line that is not a file, the index list, or the tail, and the parts sum to the total. The line counts itself, so the total is settled by recomputing until the digits stop moving. When the total exceeds `PAYLOAD_MAX_BYTES` (strictly: a payload exactly at the budget still emits in full), `--load` prints one `REPAIR:` line naming the mode's own paths, all four in manual mode and the two plus canonical rule and routing paths in generated mode, in place of the index list and the files. Overflow suppresses the whole file set rather than risk the harness truncating mid-file. The findings and the log tail still print, and the `REPAIR:` line does not change the exit status.

`LOAD:` and `PAYLOAD:` measure different things. `LOAD:` sums the same always-loaded set in both modes, in words: the entry point, `contract.md`, the learned rules, `purpose.md` and `memory.md`. The routing table is on demand. The entry point itself never prints in `--load`. `PAYLOAD:` is what one tool call carries, in bytes.

### The session-start hook limit

The session-start hook uses one status scan for both tail lengths. It prints a header line and the `--load` output, and falls back to a pointer line past its byte limit (`scripts/docs/session-start.md`). On Claude Code that limit is 10,000 bytes, and a node with a filled `contract.md` passes it in manual mode. When the header plus the output would pass `HOOK_MAX_BYTES`, `status.sh` prints a `HOOK:` line naming the header's bytes, the bytes over, and what the hook delivers instead. Run from a linked worktree that uses the main checkout's node, it counts the longer header the hook prints there. That is the output without the log tail when `--tail 0` fits, and the pointer line otherwise. The line also names the two levers: `TAIL_LINES`, with the tail's own bytes, and the memory index, with `memory.md`'s bytes against `MEMORY_INDEX_BYTES`. A node whose manifest records `hooks: none`, or that has no `session-start.sh`, prints no `HOOK:` line. `memory.md` over `MEMORY_INDEX_BYTES` draws its own `GROOM:` line (`MEMORY_INDEX_BYTES_OVERSIZE`) whether or not the hook is wired, since every session loads the index whole.

The memory `GROOM:` line names what a groom must carry over: every ticket id, constant, path, host, command, date, number with a unit, and backticked span the flagged fact holds, extracted by word shape. An undercount leaves a fact unlisted and an overcount lists a plain word; neither is a judgement about meaning. It turns "shape, never content" into a checklist the session can tick.

The entry-shape check reads an entry as everything from its `- [` marker to the next one, so a hand-wrapped narrative counts whole. It exists because the format otherwise lives only in prose and in a writer any hand edit bypasses, and every oversized entry rides the printed tail into every session's context.

## Installed skills

Skills live beside the node at `<root>/.agents/skills/`, where Codex, Gemini CLI, OpenCode, GitHub Copilot, Cursor, Amp, and Antigravity read them, and Claude Code reads them through a `.claude/skills` symlink (`tools/skills/README.md`). Other tools and installers write there too, so `status.sh` checks each installed skill against the Agent Skills specification (agentskills.io/specification). The findings are advisory, because the fix often belongs to whoever published the skill: `SKILL_FILE_MISSING` (a directory with no `SKILL.md`), `SKILL_NAME_MISMATCH` (frontmatter `name` differs from the directory), `SKILL_DESCRIPTION_MISSING`, `SKILL_DESCRIPTION_OVERSIZE` (over 1024 characters), and `SKILL_DUPLICATE` (a separate copy of the same skill under `.claude/skills/`, which several tools read beside `.agents/skills/`). A `.claude/skills` symlink to `.agents/skills` is the expected wiring and draws no finding. The finding paths are relative to the project root, not the node.

## The LOAD line

The one always-printed measurement: the always-loaded set's word total with a per-file breakdown, plus the log tail the check just printed.

No threshold, on purpose. A per-file limit that is never summed is not a limit, and three members of the set — `contract.md`, `purpose.md`, the routing table — carry no per-file trigger at all. The line is what accumulates the provenance a threshold would need.

## Configuration

`status.conf` beside the script, seeded by `node.sh init` and by `update` only when absent. Plain `KEY=value`, parsed and never executed. A key written twice takes its first line. Tune there, never in the script: `node.sh update` refreshes the script and discards edits to it, while the conf survives.

An uncommented line pins the value for this node. A commented line shows the shipped default and keeps tracking the script until uncommented. `test.sh` pins the conf's shown defaults to the script's own, so a default cannot drift into documenting a lie.

## Notes on specific checks

- **Body word counts** exclude YAML frontmatter and `<!-- -->` header comments, so fixed per-file overhead never eats the fact budget. With two comments on one line the greedy strip also drops the words between them — a slight undercount on a review trigger.
- **The per-file checks run one process per file list, not per file.** For the word thresholds, one `awk` pass gives every file an upper bound on its `wc -w` count. The exact count then runs only for a file whose bound passes the threshold, so a finding still rests on `wc -w`. One `awk` pass reads the routing table and every routed doc and reports the `INDEX:` disagreements. `scripts/tools/timing-benchmark.sh` times the result (`timing-benchmark.md`).
- **`rules/contract.md` and the learned rules** are canonical and always-loaded — the entry point's bootstrap step reads both every session — so either one missing or empty draws its own `REPAIR:` finding, the same `[[ -s "$f" ]]` shape used for `memory.md` and `session-log.md`: `REPAIR: rules/contract.md missing/empty — restore it, the entry point loads it every session`, and, only when neither `rules/learned/` holds a record nor `rules/learned.md` has content, `REPAIR: rules/learned/ missing/empty — restore the records, or rules/learned.md on a node that keeps no record directory; the entry point loads them every session`. Whenever `rules/learned/` exists and holds at least one `*.md` record, those records are the canonical source in place of the aggregate: the `LEARNED_MAX_RULES` and `LEARNED_MAX_WORDS` thresholds above then sum every record file's own bullets and body words rather than one file's, and still draw the same `GROOM: rules/learned/ > …` line at the same numbers; `rules/learned.md` is read only as the fallback on a node with no record directory yet. This is separate from the bootstrap-completion checks below, which only run once `contract.md` exists and test its content, not its presence.
- **A missing, stale, or damaged `.agent/indexes/`** draws no `GROOM:`, `REPAIR:`, or `INDEX:` line: no status finding names a path under it, because the cache is disposable and the next `index.sh ensure` rebuilds it from the canonical `rules/` and `docs/` sources this check already reads. The fault surfaces instead as `index.sh`'s own non-zero exit and its `ERROR:` and `FALLBACK:` stderr lines, which name those canonical directories to read directly meanwhile.
- **A pending migration** draws its own `REPAIR:` finding: `node.sh update` sets `migration_target` in the manifest before it mutates anything else and leaves `version` at its pre-migration value until `node.sh finalize` stamps it, so a manifest holding `migration_target` is mid-migration no matter how clean everything else checks — this line names the pending target and the `finalize` command so the finding is actionable without opening the manifest: `REPAIR: purpose.md has migration_target "<target>" pending — run node.sh finalize to stamp version <target> and clear migration_target`. `finalize` itself excludes this one line from the findings that gate it — true by definition until the run that clears it — so a pending node isn't refused unconditionally.
- **Bootstrap completion** is checked because guardrails left as template placeholders, and a `## Quality bar` left inside `contract.md` instead of split into `rules/quality-bar.md`, are the two judgement steps nothing else can tell apart from a finished node. A placeholder spans several words (`<exact command(s)>`). A filled-in line's own angle brackets are single-token (`--grep <name>`), so the required space is what keeps a real command from reading as a stub.
- **Entry-point drift** compares only files that are actually dot-agent entry points, so a hand-written `AGENTS.md` of team instructions is left alone. The same set carries the `ENTRYPOINT_MAX_WORDS` threshold: an entry point is wiring, and what grows past the template's size is project scope, constraints, or architecture restated from `purpose.md` and `docs/`, which the load path opens two steps later anyway. It is the copy no check reads and no groom pass touches, paid on every message by every tool that keeps the file resident.
- **Entry-point sections** are flagged whatever the file's size. The threshold measures bloat and the boundary is what actually breaks: a deploy command and a branch convention appended under a new `## Operations` heading cost a tenth of `ENTRYPOINT_MAX_WORDS` and never reach the node at all, so no later session finds them where the rules say they live. The canonical template is a title and a load path with no second heading anywhere, so any heading below the title is a section — content that belongs in `Project guardrails`, `purpose.md`, or a routed doc — and the flag names the first one it finds. Mirroring keeps the drift check quiet while the content stays in the wrong file, which is why the shape is checked and not only the count.
- **`docs/<area>/references/`** is the never-auto-loaded depth tier: no routing entry, no size trigger. Its files open only by explicit path from the area doc that cites them, so neither check applies.
- **A doc with more than one routing entry** draws `INDEX:` even when one entry matches its hook. Routing allows exactly one entry per doc. With two, the generated routes page publishes both, and an agent loads or skips the doc depending on which entry it reads first.
- **The `INDEX:` section check is one-directional**: a routing entry may say more than the heading — a hand-written gloss routes better than a bare title — never less.
- **A missing `architecture.md` with routed docs already present** draws its own `REPAIR:` finding, not an `INDEX:` one. The routing checks above all sit inside `[[ -s "$arch" ]]`, correctly — each compares a doc against its entry in a table that has to exist first — but that guard leaves the table's own absence unchecked: a node whose `docs/` holds routed documents and no `architecture.md` at all passed silently. `docs.sh` creates `architecture.md` automatically the first time a doc is scaffolded, so this state only reaches a hand-edited or partially copied node. It is `REPAIR:` and not `INDEX:` because `INDEX:` means a `docs/` file and the routing table *disagree* — both sides have to exist for there to be a disagreement. A missing table is an absent canonical file, the same class as a missing `contract.md` or `learned.md`, so it takes the `REPAIR:` prefix instead. The check walks `docs/*.md` and `docs/*/*.md`, the same membership the routing loop above uses — excluding `architecture.md` itself and anything under a `references/` path, since that tier has nothing to route — and stops at the first routed doc found, so the node draws exactly one line no matter how many routed docs it holds.
- **The memory index check** parses only each index line's own link, the first `[title](memory/…)`, so a hook that mentions another memory path is never counted.
- **The native-memory check** reads only three settings files — `.claude/settings.json`, `.claude/settings.local.json`, and `$HOME/.claude/settings.json` — textually, for one key, `autoMemoryEnabled`. It does not evaluate the tool's managed or enterprise settings, command-line setting overrides, or environment overrides, so a clean result establishes only that these files request the tool's own store off, not that it is off.
