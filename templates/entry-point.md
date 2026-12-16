<!-- Canonical entry-point template — manual indexes mode (the default). Copy into each tool's entry-point filename (CLAUDE.md and AGENTS.md, plus .github/copilot-instructions.md when the team uses Copilot Chat or code review). Use templates/entry-point-generated.md instead when the node's purpose.md manifest carries `indexes: generated`; the two stay identical mirrors only within one node's own set of tool files, never across the two modes. The operating model's wiring matrix records what each tool reads. Fill every <…> placeholder, then delete this comment. Keep all entry points identical. This file is wiring — the load path and nothing else. Never grow it into a second copy of `.agent/purpose.md`: `status.sh` flags any heading below the title, because a new section here is project content that never reached `.agent/`. -->
# <Project> — Session Bootstrap

<One line: stack, key dirs, package managers.> Everything else about this project lives in `.agent/` and loads in the steps below. Never restate it here.

**The whole conversation is one session.** These steps run once before you answer, plan, or edit, even for a one-line request. A new user message does not start a new session. Do not open this file with a tool when its content is already present in your context.

1. Run `bash .agent/scripts/status.sh --load` once. Reuse a `dot-agent session-start hook` block containing this output. A pointer alone means run the call. Read the output here, without reopening files. Resolve REPAIR:/INDEX: before relying on affected context. GROOM: follows checkpoint policy. The output includes binding learned rules and contract, purpose, memory index and recent entries.
2. Read matching memory facts. Find area docs with `bash .agent/scripts/docs.sh route --query "task terms"`, adding `--paths` for known files. Open the relevant sources directly, including applicable catalogs and gotchas. Skip `.agent/docs/architecture.md` when the results cover the task. Use it for gaps or unclear matches. Repeat discovery when the task changes area.

After a context compaction, a handoff or a branch switch, rerun these steps with fresh output. A summary cannot replace them.

Subagents, run focused tests directly and report results, blockers and any lesson with its evidence. Write `.agent/` only through its scripts, lessons only. Flags are the orchestrator's to handle, and so is `checkpoint.sh`. Leave configured checks and logging to it too.

Main session only. Before handing back changed work, run `bash .agent/scripts/checkpoint.sh --tool <tool> --area <area> --checks <configured-check> --summary "<task and outcome, ≤25 words, no paths or ids>"`. It runs review, status, verification, and logging. Reuse a current receipt with `--verification <id>`. For failed or manual-only work, use `--verify fail` or `--verify n/a`. Use `--node-only` for an explicit ignored-node write. Fix blocking findings and retry. Unchanged completed content logs once. Read-only turns need no entry.

Check names live in `.agent/scripts/checks.sh`. Helper `--help` explains details. `checkpoint.conf` controls maintenance policy.

Keep every entry-point mirror identical.
