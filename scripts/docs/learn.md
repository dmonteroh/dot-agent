# learn.sh — the learned-record lookup and upsert helper

Finds existing discoveries in generated records under `<root>/.agent/rules/learned/` or manual bullets in `<root>/.agent/rules/learned.md`. It writes generated records under minted identities and revises or retires them against their current versions.

The helper checks bullet grammar and exact duplicates. A create that resembles a record or a contract section requires the agent's judgment. The agent decides semantic equivalence, durable value, and the owning surface under the preset's admission rules. `pending` and `resolve` manage the one-time backlog that migration could not classify. See [Reconciling the migration backlog](#reconciling-the-migration-backlog).

```
Usage: learn.sh lookup   --file <path|-> [root]
       learn.sh new      --file <path|-> [--distinct-from <id>[,<id>...]] [--surface learned|memory|docs|gotchas] [root]
       learn.sh revise   <id> --file <path|-> --expected <version> [root]
       learn.sh retire   <id> --expected <version> --enforced-by <path> [root]
       learn.sh pending  [root]
       learn.sh resolve  --id <id> --disposition <value> [root]
```

`root` defaults to `.` — the project root holding `.agent/`. A record lives at `<root>/.agent/rules/learned/<id>.md`; `<id>` is its filename without `.md`, a minted 12-character lowercase-hex identity — the same scheme `node.sh` mints during migration, so a record's identity never depends on where its text came from. `--file -` reads the candidate body from stdin, so a multi-line record never has to survive shell quoting as an argument string; omitting `--file` where a body is required is a usage error rather than a run that blocks on a terminal.

`<version>` is `git hash-object --no-filters -- <record>` of the record file — the same content digest `index.sh` already uses for every canonical source. Read it directly with `git hash-object --no-filters -- <root>/.agent/rules/learned/<id>.md`, or take it off a prior `lookup`, `new`, or `revise` result line. A record with no file on disk reads as the literal version `absent`. Passing `--expected absent` against an `<id>` nothing has written yet clears the ordinary stale check, since the current version is also the literal string `absent` — but `revise` and `retire` each then run a dedicated absent-record check and refuse at exit 2 rather than letting a create or a no-op through silently.

## Commands

- **`lookup`** — reports what already exists without writing anything. It searches individual records on generated nodes and the canonical hand-maintained `rules/learned.md` bullets on manual nodes, without creating or migrating either storage form. Results retain the legacy three-field interface: `duplicate|overlap\t<path-formed-from-root>\t<version>`, with duplicates first. A generated node gets one line per matching record. A manual node gets at most one `duplicate` line and one `overlap` line, because every rule there shares the file's path and version. Always exits 0, whether or not it found anything — it is a read, not a refusal.
- **`new`** — writes the candidate under a freshly minted identity. On a node whose manifest says `indexes: generated` and whose `rules/learned/` does not exist yet — a fresh `init`, since only the migration creates that directory — the first `new` creates it; `index.sh` then treats the records as canonical and regenerates the gitignored `rules/learned.md` from them. A manual-mode node with no directory still refuses, because there `rules/learned.md` is the hand-kept source. Refuses an exact duplicate of an existing record. Refuses a candidate near existing records or contract sections until `--distinct-from` names every one of them. See [Near candidates](#near-candidates). `--surface` defaults to `learned`; any other value is refused, naming the writer that actually owns that surface.
- **`revise`** — rewrites an existing record's body in place, keeping its filename (its identity) unchanged. Requires `--expected <version>`, checked once before preparing the replacement and again immediately before publishing it. Either stale result refuses at exit 3 and prints the current version. A revise whose candidate has the same body after removing its leading date — whether against its target or another record — is the same duplicate refusal `new` gives, not a no-op success.
- **`retire`** — removes an existing record. Also requires `--expected <version>`, checked once before the operation and again immediately before removal. Either stale result refuses at exit 3 and preserves the current record. It also requires `--enforced-by <path>`: the check, script, doc, contract section, or surviving record that enforces the rule once the record is gone. The path is relative to the project root and must exist there. An absolute path, a path that leaves the root, a missing path, or the record being retired itself refuses at exit 2 before anything is read or removed. `learn.sh` checks that the path exists, not that it really enforces the rule: that judgment stays with the agent, and the groom skill asks for it in the checkpoint summary. The flag closes the v6.2 `retro-rule-expiry` failure, where a tidy-up deleted the one rule nothing else stated.
- **`pending`** — lists the migration's open `semantic-review-pending` and `hook-missing` items from `<root>/.agent/migration-inventory.md`. A read, never a write; always exits 0. See [Reconciling the migration backlog](#reconciling-the-migration-backlog).
- **`resolve`** — closes one pending item by rewriting its disposition field, after checking that the disposition is already true of the node on disk. Never repairs a record or a doc itself. See [Reconciling the migration backlog](#reconciling-the-migration-backlog).

## Exit status

| Code | Meaning |
| --- | --- |
| 0 | success — the result line is on stdout; `lookup` and `pending` always return this |
| 2 | usage error, or an operation that could not be carried out (a filesystem failure, 100 consecutive identity collisions while minting, or a `resolve` precondition refusal) |
| 3 | stale `--expected` on `revise` or `retire` — stderr names the current version |
| 4 | judgment required — `new` found a near record or contract section that `--distinct-from` does not name |
| 5 | exact duplicate — the candidate body after its leading date matches a record that already holds it |
| 6 | malformed candidate — the body is not exactly one top-level `- [YYYY-MM-DD] ` bullet |
| 7 | surface refusal — the record directory does not exist yet, or the candidate names another surface |

1 is never returned. Among the shipped scripts it means "a finding"; this helper reports none of its own — every outcome above is either a write or a refusal, never a judgment call it renders on someone else's behalf.

## The record grammar it enforces

A candidate must be exactly one top-level `- [YYYY-MM-DD] <imperative rule>. Trigger: <cause, optional>.` bullet, plus whatever continuation lines (indented sub-bullets, a blank line and a further paragraph) belong to that same bullet — the format `node.sh init` writes into `rules/learned.md` and every preset mirrors. A second top-level bullet, a frontmatter block, or a Markdown heading anywhere in the body is refused before anything is written. The preset's "imperative, ≤40 words" line is a curation rule, not a parser rule. A candidate over that ceiling is written without a message, because a message reads as a request for a second write, and a refusal would make a record that predates the ceiling impossible to reconcile.

A record file holds its bullet span verbatim and nothing else: no `id:` line, no heading, no header of any kind. `index.sh` concatenates every record's body behind one shared header to regenerate `rules/learned.md`, so anything a record carried beyond its rule text would render into that file and into every rule page built from it.

## Duplicate and overlap

Duplicate checks compare bodies exactly after removing the initial `- [YYYY-MM-DD] ` provenance prefix. An otherwise identical rule stamped on another day remains an exact duplicate.

`lookup`'s overlap check lowercases the text and strips everything except letters and digits. It retains words longer than two characters, excluding a short stopword list. `trigger` is excluded because the record label would otherwise overlap nearly every pair. A rule about a database trigger also loses that retrieval term. It compares the rule clause without its `Trigger:` clause and lists a record or rule as `overlap` only when it is near by the record threshold `new` uses, below. The two commands therefore list the same records. Generated records use one batch scan instead of a separate comparison process per record.

### Near candidates

`new` compares the rule clause, without its `Trigger:` clause, using the same terms. Two thresholds decide what counts as near, both chosen defaults:

- A record is near when the two rules share a quarter of the shorter one's terms, and at least two.
- A `## ` section of `rules/contract.md` or `rules/quality-bar.md` is near when it holds half of the candidate's terms, and at least five.

Only ASCII letters and digits make terms, so a rule written in another script has none and passes both thresholds. One shared term, the test `lookup` used before v6.3, listed nearly every record, and a list that long is copied without being read.

The refusal prints each near record with its rule, and each near section as `contract:<heading>` or `quality-bar:<heading>`. If a record covers the candidate, revise that record. If a section covers it, the rule is not a learned rule, and a wrong or incomplete section is fixed there. Otherwise run the call again with `--distinct-from` and every id, separated by commas. A record's id is its file name without `.md`. A call that names only some of them is refused with the rest. The flag may be given more than once.

Naming an id does not prove its rule was compared. It makes the shortest way past the gate run through the list.

## What it deliberately does not decide

Whether two candidates are synonymous, contradictory, or genuinely distinct once they overlap; whether a discovery is worth recording at all; and which surface — `rules/learned/`, a memory fact, a routed doc, or an area doc's own `## Gotchas` section — a discovery belongs to in the first place. `--surface` only lets the caller state that decision so `learn.sh` can refuse to act on it; it never makes the decision itself.

## After a write

`new`, `revise`, and `retire` serialize with one data-only `.learn-writer.lock` directory inside `rules/learned/`, covering duplicate checks and publication for cooperating `learn.sh` writers. A concurrent cooperating writer waits up to `DA_LOCK_WAIT_SECONDS` (default 10) for the lock, then is refused at exit 2 and can retry after the first command finishes. The lock is taken through `runtime.sh`, so a lock whose writer died is recovered as it is for `log.sh` and `memory.sh` (`scripts/docs/runtime.md`). The lock does not cover an editor or other program that writes record files directly. The publication-time version check catches noncooperating changes made after the first read. It is not an atomic compare-and-swap. A direct write can still race the final check and subsequent rename or removal.

`revise` and `retire` first copy the record to `.agent/archive/replaced/learned/<id>.<version>.md`, where `<version>` is the first 12 characters of its digest, and name the copy on stderr. A copy that cannot be written refuses the call and leaves the record unchanged. Nothing loads or searches these copies. Retiring the last rule archives the generated `learned.md` as well, and names that copy too. Delete every copy named when the old text held a secret. A manual-mode node has no writer for `rules/learned.md`, so hand edits there keep no copy.

When `<root>/.agent/purpose.md` says `indexes: generated`, a successful `new`, `revise`, or `retire` runs the node's own `.agent/scripts/index.sh ensure` so the regenerated `rules/learned.md` and any cached pages reflect the write immediately. An absent or failing indexer prints one warning naming `.agent/rules/` and `.agent/docs/` as the canonical read path and does not change `learn.sh`'s own exit status — a cache fault is not a defect, and a freshly cloned or gitignored worktree can have no indexer installed yet.

## Reconciling the migration backlog

`node.sh update`'s one-time migration marks a rule record `semantic-review-pending` when its span carried an indented sub-bullet or a second paragraph after a blank line — a shape a mechanical split cannot safely resolve on its own — and marks a doc `hook-missing` when it could not trust `architecture.md` enough to backfill the doc's own `<!-- Read when: … -->` header. Both classes are recorded, verbatim, as the last field of one line in `<root>/.agent/migration-inventory.md`. `pending` lists every open line from that file; `resolve` closes one, after the agent has done the actual work outside this script. Neither command judges: `pending` is a read, and `resolve` only checks that the fact it is about to record is already true of the node on disk.

### `pending`

`learn.sh pending [root]` prints one line per item still `semantic-review-pending` or `hook-missing`:

```
<label> | <disposition> | <path> | version=<value>
```

`<label>` and `<path>` are the inventory's own fields: `<label>` is everything on the item's line before its `id=` field, `<path>` is that field's value. A rule item's `<value>` is a fresh `git hash-object --no-filters --` of its own record, so a caller always resolves against the version actually on disk; a doc item — which has no record of its own — prints `version=-`. The listing ends with one line reading `<n> pending`. It exits 0 with no output at all, not even a `0 pending` line, when `migration-inventory.md` is absent or carries no pending item — printing nothing is how a caller tells "checked, nothing open" apart from a run that failed before it checked. `pending` never writes.

### `resolve`

`learn.sh resolve --id <id> --disposition <value> [root]` rewrites one item line's disposition field, matched by an exact comparison against that line's `id=<id>` field — never a whole-line pattern. Nothing else in the file changes: not that line's label or location, not any other line, not the title or the prose above the items.

Accepted `--disposition` values:

- **`migrated`** — the item is closed as-is. On a rule item this asserts its own record still exists under its original identity; on a doc item it asserts the doc's first five lines now carry a `<!-- Read when: … -->` header — the same predicate `backfill_doc_hook` used to mark it `hook-missing` in the first place.
- **`migrated (split into <id>[, <id>]…)`** — rule-only. Asserts a record exists at `rules/learned/<id>.md` for every identity named. The item's own original identity is never one of them: a split revises the original record in place and mints the other half under a new identity, so the original continuing to exist is exactly what a plain `migrated` on that same id already means.
- **`migrated (merged into <id>)`** — rule-only. Asserts a record exists at `rules/learned/<id>.md`, the surviving target. What becomes of the item's own record is the agent's call — usually retired once its content is folded in, sometimes left in place — and `resolve` does not check either way.
- **`retired`** — rule-only. Asserts the item's own record no longer exists at `rules/learned/<id>.md`.

Split, merge, and retired are refused on a doc item, named as the three rule-only forms: a doc has no record to split or merge, and nothing in the learning corpus deletes a doc, so `retired` would assert something no command performs.

`resolve` never creates, edits, splits, merges, or deletes a record or a doc — it only checks that the disposition it is about to write down is already true, then writes it down. The agent does the actual work first, with the ordinary write commands: `new` and `revise` for a split, `revise` and `retire` for a merge, `retire` alone for a retirement. Every refusal below names what it checked and writes nothing:

- `--id` or `--disposition` missing.
- `migration-inventory.md` absent.
- the id matches no line, or matches more than one line — the latter only reachable by hand-editing the inventory, since nothing else can put one id on two lines.
- the matched item's current disposition is neither `semantic-review-pending` nor `hook-missing` — it was already resolved, or was never pending.
- `--disposition` is not one of the four accepted forms, or names something that is not a 12-lowercase-hex identity.
- split, merge, or retired named against a doc item.
- the on-disk check for the accepted form and item type fails: a named identity has no record file, a `retired` rule item's record still exists, or a `migrated` doc's first five lines still carry no `<!-- Read when: … -->` header.

Every usage error and every refusal above exits at code 2, the same "usage error, or an operation that could not be carried out" class the rest of `learn.sh` already uses — see Exit status above.

### Repairing a `hook-missing` doc

`docs.sh sync --name <file> --read-when "…"` repairs a `hook-missing` doc without inventing the missing text. It prepends the supplied hook when the document has none, adds or updates the single `architecture.md` entry, and derives `Sections:` from headings outside code fences while preserving the existing body. Duplicate document hooks, routing entries, or metadata rows cause refusal. Reduce each to one intended value before retrying.

After sync succeeds, `resolve --id <file> --disposition migrated` closes the inventory line, checking the same header predicate the migration used to open it. `resolve` records the already-completed repair and never performs it itself. The older `rehook` command remains intentionally strict for compatibility and still handles a document and routing entry that both already exist.

### Why the shell refuses to judge, and why this is one-time

Whether a nested sub-bullet is really two separate rules, whether two rules mean the same thing and should merge, and what a doc's `Read when:` hook should actually say are calls only the agent can make — exactly why `classify_rule_span` and `backfill_doc_hook` stopped short and left the item pending rather than guessing. `pending` and `resolve` exist only to make that backlog visible and closeable, not to shrink it themselves. `migrate_learned_and_docs` is a no-op on any node whose `rules/learned/` already holds a record, so this backlog opens exactly once per node, at the update that first migrates it; a node with no pending items has nothing left for either command to do, and neither runs as part of any later bootstrap or update.
