# dot-agent

[![CI](https://github.com/dmonteroh/dot-agent/actions/workflows/ci.yml/badge.svg)](https://github.com/dmonteroh/dot-agent/actions/workflows/ci.yml)

dot-agent gives coding agents project memory across sessions and lets teams share the rules and docs their agents use. It adds a `.agent/` folder to your repo for project rules, docs, and facts worth keeping. If you tell Claude Code that every new API route needs an entry in your permissions table, it can save that rule. A later Codex session can follow it when adding a route.

## Install

Open your project in your coding agent and paste this prompt.

```text
Install dot-agent in this project from https://github.com/dmonteroh/dot-agent.
Follow “What happens during bootstrap” in operating-model.md.
Ask me which tracking mode to use before changing the project.
Run the status check after setup. Resolve any REPAIR findings.
```

Choose `track-shared` to share the project purpose, rules, docs, and the node's scripts through Git while keeping memory and the session log local. Choose `ignore-all` to keep `.agent/` local or `track-all` to share memory and the session log too. [Tracking modes](operating-model.md#tracking-modes)

Your agent will run the installed scripts locally. The installer uses Python 3 to configure session-start hooks for Claude Code and Codex. Codex requires one-time hook approval per checkout. [Trust and permissions](operating-model.md#the-trust-contract) · [Hook setup](scripts/docs/session-start.md) · [Other tool entry points](operating-model.md#wiring-your-tools)

## Update an existing setup

Paste this into your coding agent if the project already has `.agent/`. After the update is committed, a fresh `track-shared` clone already holds the scripts.

```text
Update this project’s dot-agent setup from https://github.com/dmonteroh/dot-agent.
Follow the update procedure in operating-model.md. Preserve project-specific
rules and existing memory. Refresh the entry points. Finalize any pending
migration after reconciling the project’s setup. Tell me what changed.
```

[Update guide](operating-model.md#updating-existing-nodes)

## What goes in `.agent/`

| Path | What it holds |
| --- | --- |
| `purpose.md` | What the project does, who it serves, and its main constraints. |
| `rules/` | Project instructions, learned rules, and the criteria for reviewing work. |
| `docs/` | How parts of the project work, with a routing table that tells agents when to read each page. |
| `memory.md` and `memory/` | An index and one Markdown file per fact. For example, a pending decision that affects future work. |
| `session-log.md` | Short records of completed work and its verification status. |
| `scripts/` | Local helpers for loading context, checking its structure, and recording work. |

[Full directory structure](operating-model.md#directory-structure)

## The idea

Keep project knowledge beside the code it describes. `.agent/` stores that knowledge in plain Markdown, so teams can change coding tools and keep the same context. Teams can review and revert shared rules and docs in Git, just like code.

A correction can become a project rule. A discovery about how the code works can become part of the docs for that area. As the folder grows, the agent still starts with a small set of files. Local scripts flag facts missing from the index and routes that disagree with their docs.

## How agents load and update context

`AGENTS.md` and `CLAUDE.md` tell each tool how to load the same project files. With the default setup, each session starts with the project purpose, rules, memory index, and recent log entries. The agent then opens only the memory facts and docs that match the task. `docs.sh route --query "refund retry"` finds them by topic. It also searches the [project's own Markdown](scripts/docs/docs.md#project-docs), so a runbook stays in one place. [Load order](operating-model.md#the-load-order)

As work changes the project, the agent updates the relevant docs or records a fact a later session will need. `status.sh` checks that the memory index matches its files and that the routing table matches the docs.

After changing files, the agent runs `checkpoint.sh` to review the diff, run project checks, and record the outcome in `.agent/session-log.md`. Checkpoint reads findings from `status.sh --format tsv`. The default strict policy blocks the checkpoint on findings that require action. [Checkpoint reference](scripts/docs/checkpoint.md)

## Using dot-agent with a team

With `track-shared`, a learned rule or a change to the project docs can go through the same pull request review as the code. Once merged, the change reaches teammates through Git, even when they use different coding agents. [What each tracking mode shares](scripts/docs/node.md#storage-contract)

Each project has its own `.agent/` folder. A monorepo can add one inside a package that needs its own context, such as API conventions that apply only to that package. [Project and package setup](operating-model.md#nodes-live-in-projects)

## Documentation and development

- [Operating model](operating-model.md) · [Script reference](scripts/docs/) · [Changelog](CHANGELOG.md)
- Presets for [software development](presets/software-development.md), [academic research](presets/academic-research.md), and [domain knowledge](presets/domain-knowledge.md)
- [Contributor checks](scripts/docs/test.md) · [Agent behavior evaluations](evals/README.md)

Adapted from [jlonardi/dot-agent](https://github.com/jlonardi/dot-agent). [MIT license](LICENSE)
