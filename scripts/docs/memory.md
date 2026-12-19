# memory.sh — the fact writer

Scaffolds a fact file and its `memory.md` index line as one operation. This is a two-place write that drifts when done by hand. The point of the script is to make that drift impossible, not just to detect it. (`status.sh`'s `REPAIR:` check does the detecting for facts written by hand.)

```
Usage: memory.sh lookup --query <text> [--project] [--limit <n>] [root]
       memory.sh new --slug <slug> --title <title> --hook <hook> (--fact "…" | --file <path|->) \
         [--scope <project|package|root>] [--type <fact|reference>] [root]
       memory.sh supersede --slug <slug> (--fact "…" | --file <path|->) \
         [--expected <digest>] [--drop <value>]... \
         [--scope <project|package|root>] [--type <fact|reference>] [root]
```

`root` defaults to `.` and `scope` defaults to `project`, `type` to `fact`. Writes `<root>/.agent/memory/<slug>.md` and appends its index line to `<root>/.agent/memory.md` — both or neither: every check runs before any write happens. A linked worktree whose `.agent` has no session log of its own reads and writes the main checkout's memory (`scripts/docs/runtime.md`), so a fact written there survives the worktree.

`new` and `supersede` end their output with `written` or `superseded`, the slug, and the fact file's version, separated by tabs. The version is what `--expected` takes.

`new` also prints a `NEAR:` line for up to three existing facts whose words resemble the new one, with the `supersede` command to use when they state the same thing. It is a notice, and the fact is already written. Wording cannot tell a correction from a neighboring fact, so the writer decides. A fact is near when it shares at least three words with the new one and at least half the words of the shorter of the two. Both limits are chosen defaults.

No size gate. Writes are never refused for length. `status.sh` flags outliers on the load path for grooming.

`--file -` reads a multi-line body from standard input. `--fact` remains available for compatibility. Exactly one body source is accepted. Writes are staged beside their targets and renamed into place.

## Canonical lookup

`lookup` searches the initialized node's purpose, rules, memory index, fact files, and explicitly routed docs. The rules include manual `rules/learned.md` or generated `rules/learned/*.md` records. `docs/architecture.md` identifies the routed docs. It never scans the project generally or the user's home. The default limit is 20 and the accepted range is 1–100. When more matches exist, stdout remains records only and one stderr notice reports shown/total counts plus the larger `--limit` to try.

Each result is `exact|overlap<TAB>.agent/path<TAB>version<TAB>excerpt`. Paths are project-relative, versions are Git object digests, and excerpts are single-line and capped at 240 characters. Case-insensitive phrase and identifier matches come first. The other results follow in order of how many distinct query words each file holds, then how many its best line holds. The excerpt is the line that matched best, and a fact's frontmatter is not searched. A plain word matches through its common English endings, so `backups` finds `backup`. A word holding a digit or punctuation, such as a path or a flag, matches only as written. Lookup counts all matches but batches version reads only for the selected files. No output means no canonical match. It does not grant permission to write.

Add `--project` before writing something the project may already document. The search then also reads each [project source](docs.md#project-sources) an area guide links, and its paths have no `.agent/` prefix. On an equal match the project file comes first, so `--limit 1` returns it rather than a private note. A fact and its `memory.md` line share one result, as do a guide and its routing entry. When only the index line matched, the result names the fact and quotes that line. Only a fact's version is one that `supersede --expected` takes. When a linked source cannot be read, the call prints what it found, names the link on stderr and exits 1, because a missing answer then proves nothing.

## Superseding

`memory.sh supersede --slug <slug> --fact "…"` rewrites an existing fact file's body and restamps its `date` frontmatter to today. The filename is kept, which is what makes it a supersede rather than a new fact, and the `memory.md` index line is left alone — a superseded fact usually keeps the same title and hook, and when it does not, that line is one hand edit. `scope` and `type` carry forward from the file unless `--scope` or `--type` overrides them.

`--expected <digest>` compares a fresh `git hash-object --no-filters --` digest during validation and rechecks it immediately before replacing the file. A stale value refuses at exit 3 and prints the current version. This is optimistic stale-write protection, not an atomic compare-and-swap against noncooperating writers: the final check and rename are still separate filesystem operations. Omitting it retains the legacy supersede behavior.

It refuses a fact file that does not exist (use `new`) and one `memory.md` does not index. The second refusal is the point: rewriting an unindexed file leaves the two-place write exactly as split as writing it by hand does. Add the index line, then supersede.

A supersede changes the fact, never what the node knows. Before it writes, it reads the old text for names a rewrite loses only by mistake: paths, URLs, hosts, tickets such as `PAY-318`, constants such as `API_KEY`, dates, flags, and code names such as `submitPayment`. Each must still be in the new text or in another node file (the session log, `scripts/`, `indexes/`, and `archive/replaced/` do not count), matched without case. If one is not, it refuses and names them, and the fact is unchanged. Splitting a fact into a doc therefore writes the doc first. `--drop <value>`, repeatable, names one that is no longer true; name it as false in your report too. A trailing `'s` is not part of a name. Splitting a fact writes into the routed doc for its area, not a new fact. A number or a counted thing (`200ms`, `three attempts`) an update replaces is not refused: the success output names each one no node file holds any more, so a false one can be reported and a true one put back. A number is held only with its unit, spaced or not, and with no digit beside it, so `HTTP 200` does not hold `200ms`. Each `--drop` value and each dropped number is recorded under `.agent/.state/`, and the next `checkpoint.sh` lists them as `DROPPED:` for the report. An identifier embedded in a longer name does not preserve the shorter one. Each `--drop` argument names a complete value. The check reads node files until it finds every retained value.

Before the rewrite, the old file is copied to `.agent/archive/replaced/memory/<slug>.<version>.md`, where `<version>` is the first 12 characters of its digest. The success output names the copy. To undo a supersede, pass the text below the copy's frontmatter to another one. Nothing loads or searches these copies, and the name check above does not count them. They stay until someone deletes them, so delete the copy when the old text held a secret. A copy that cannot be written refuses the supersede.

The rewrite goes to a temporary file beside the fact and is renamed over it, so a write that fails leaves the previous fact intact rather than half-gone.

## The fact file carries no header contract

It holds its frontmatter and the fact, and nothing else. Every other canonical file carries its own contract because there is one of it. `memory/` is the only tier with N files, where a header is paid once per fact and outweighs the fact itself. The contract lives once in `memory.md`'s header, which loads every session and is the tier's index.

`memory.sh` also states the contract in its own output, where it reaches the session doing the writing instead of every later read.

Before writing, search `purpose.md`, `rules/`, routed docs, relevant source, and existing facts. If one already states the knowledge, update that source or its routing and write no fact. Stable knowledge about how the system works belongs in `docs/`. `architecture.md` already routes it, so memory adds no pointer. A harness or tool defect fixed at its source creates no compensating fact.
