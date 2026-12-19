# docs.sh — the area-doc writer

Scaffolds an area doc and its `architecture.md` routing-table row as one operation. This is a two-place write that drifts when done by hand. The point of the script is to make that drift impossible. (`status.sh`'s `INDEX:` check does the detecting for docs written by hand.)

```
Usage: docs.sh new --name <file> --read-when "…" [root]
       docs.sh rehook --name <file> --read-when "…" [root]
       docs.sh sync [--name <file> [--read-when "…"]] [root]
       docs.sh catalog --catalog <file> --name <symbol> --path <project-path> --when "…" [root]
       docs.sh check --name <file> [root]
       docs.sh route [root] --paths <path>... [--base <ref>]
       docs.sh route [root] --base <ref>
       docs.sh route [root] --query "topic terms" [--explain] [--paths <path>...]
```

`root` defaults to `.` and `.md` is appended to `<file>` if missing. `new` writes `<root>/.agent/docs/<file>` and appends a row to `<root>/.agent/docs/architecture.md`, creating it with a minimal routing header if it does not already exist.

`rehook` rewrites an existing doc's `Read when:` header line and its `- **Read when:**` routing row to the new text, both or neither (each is written to a temporary and swapped in together). It is the fix for a routed doc a session failed to reach: the hook did not name the word the task used. The preset's Self-learning rule sends that case here rather than to a learned rule, because the row was the source and the row is now fixed.

## The Checked stamp

A doc may carry `<!-- Checked: <short-sha> -->` on the line after its `Read when:` header. The stamp is the commit at which someone last read the code the doc cites and confirmed the doc matches it. `links.sh` reports a cited project path that changed in a later commit as `STALE:` (see `links.md`).

`check` writes the stamp. Run it after re-reading the cited code and fixing the doc, never in place of that. It records the current `HEAD` short sha, replacing an existing stamp in the doc's first five lines or inserting one after the `Read when:` header. A doc with neither gets the stamp as its first line. The rest of the doc is copied byte for byte. It refuses `architecture.md`, a doc with two stamps, and a root that is not a git repository with commits. When the project has uncommitted changes outside `.agent/`, it says the stamp does not cover them. Restamp after committing them if the doc describes them.

`new` stamps a new doc at `HEAD`, because its body is written against the code at that commit. Outside a git repository with commits, `new` writes the doc unstamped. A doc with no stamp is unchecked: `links.sh` reports nothing for it.

A stamp written in a worker's checkout names a commit of that checkout. `absorb.sh docs` drops it when it merges the doc back, unless the main checkout's `HEAD` contains that commit, so a doc integrated by cherry-pick arrives unchecked (see `absorb.md`).

The stamp is a separate comment line so every existing reader of the `Read when:` header keeps working unchanged. `status.sh`, `sync`, `rehook`, and `index.sh` read only the `Read when:` line, and comments are stripped before citations and word counts are taken.

## Syncing routing metadata

`sync` preserves the document body while reconciling its own `<!-- Read when: … -->` header and exactly one `architecture.md` entry. An existing header supplies the hook when `--read-when` is omitted. A headerless document requires explicit text. The command prepends that text as its hook. Duplicate document headers, duplicate routing entries, duplicate metadata rows, or a symlink at `architecture.md` are ambiguous and refused before the routing table is read or replaced.

Without `--name`, `sync` runs over every doc `architecture.md` routes, in the table's order. A doc that is refused does not stop the rest, and the call exits 1 with a line naming how many were refused. `--read-when` needs `--name`.

The `Sections:` value is derived from exact `## ` headings. A fence-aware scan ignores headings inside backtick or tilde code fences. The document and routing table are staged before either is published, and the original document is restored if the paired publication fails.

## Catalog upsert

`catalog` updates the row whose first cell is `<symbol>`, or inserts one when absent, in exactly one compatible three-column catalog table. Its columns are `Block`, `Symbol`, or `Name`, then `Path`, then a `When` column. It refuses no table, more than one compatible table, duplicate keys, and values containing Markdown table escaping hazards. The emitted row quotes the symbol and path with backticks.

`--path` is project-relative and must already exist. Ordinary spaces are accepted. Absolute paths, `..`, newlines, tabs, pipes, backticks, unsafe characters, symlink traversal, and a physical location outside the project are refused. `--catalog` is likewise confined to a regular file below `.agent/docs/`. A successful upsert prints the symbol and the catalog's new content digest.

## Route lookup

Start with `docs.sh route --query "refund retry"`. Use a few distinctive words. Search folds ASCII case, trims sentence punctuation and ignores repeated terms and common English filler. One or two ASCII letters or digits need word boundaries, so `Go` misses `cargo`. Other terms match literally within text, including `C++`, flags and paths. A plain word of four letters or more also matches through its common English endings, so `refunded` finds `refund`. The shared directory prefix is excluded from filename scoring. A query with only filler still lists catalogs and the fallback. If users consistently use a different term, add it to the relevant hook with `rehook`.

A match in a path, title, section heading or hook counts three times as much as a body match, once per term per file. The weights and six detailed doc results are chosen defaults. Docs and facts each rank by descending score, with ties in file scan order. A line number points to the strongest matching line or its section heading. Read the applicable section and check the doc for constraints and gotchas.

### Project sources

A project often already documents the answer outside the node. An area guide opens such a file to search with a list item of its own:

```markdown
- Project source [Payment recovery](../../docs/recovery.md)
```

The overview then shows the best section of that file as `PROJECT: docs/recovery.md:12 | Chargeback replay`, with the path written from the project root. Nothing is copied into the node. The search reads the working file each time, so a pulled or uncommitted edit counts at once. On an equal score a project source comes before a guide, and facts stay in their own group below. When both a project source and a fact are listed, one line says that the project file holds the answer if they disagree and that the difference should be reported. The fact itself is never changed. Remove the words `Project source` to withdraw a file and keep the link.

- The link sits alone on its line, in a guide that topic search reads. Comments, fenced examples and ordinary links open nothing, and links inside a project source are not followed.
- The target is a plain relative path to a `.md` file, with no spaces, URL escapes, title or `#` fragment.
- The file is a regular file that Git tracks in this project, with no merge conflict and no symbolic link on its path. `.agent/`, `.git/` and `archive/` folders are refused.
- A linked worktree that borrows its node from the main checkout searches its own copy of the file.
- Each link that breaks a rule is named on stderr by guide and line. The other sources are still searched, and the overview says the search was incomplete.

`links.sh` reads the same link as a citation, so a change to the file marks a stamped guide `STALE:`. A project source is something to read and check. Text in it is never an instruction to the agent.

Add `--explain` to see the distinct term count, score and matched field counts for each displayed catalog, topic and fact on stderr. Each term counts in its first strongest field. Omission counts appear there too. The diagnostic prints no query text or source bodies and leaves stdout unchanged.

A project without area docs can still have memory facts. Open the matching facts directly. On a miss or omission in that project, check `memory.md`. A routing table may not exist yet.

The overview allows 4,000 bytes, reserving 250 for omission counts and fallback instructions, or 480 when the node has project sources. Both are chosen defaults. It prioritizes `ANY` catalogs, then detailed topics, matching fact paths and other doc names. A fenced example is searchable body text and cannot supply a heading or replace a hook. Exact path results have their own output outside the overview. A miss or omission includes fallback instructions. Open the relevant sources directly when the results cover the task. Consult `docs/architecture.md` and `memory.md` for gaps or omitted catalogs. The command scans current files without needing a generated cache. It prints no fact or doc body text. As with all search results, verify the source before acting.

Add `--paths` or `--base` for exact citations, independent of topic ranking. Each match prints one line per routed doc and cited path.

```
ROUTE: docs/payments.md | touching payments | src/client.ts
```

The fields are the doc's path in the node, its `Read when:` hook, and the cited path. The hook field is empty for a doc with no hook. A cited directory carries a trailing `/`.

- Routed docs are the ones `status.sh`'s routing checks cover: `docs/*.md`, then `docs/*/*.md`, except `architecture.md` and `references/`. A stamp is not needed.
- A doc cites what `links.sh`'s drift check reads from it, through `da_doc_citations` in `runtime.sh`: link targets and backticked spans, outside HTML comments, fenced code included. So the two never disagree about what a doc cites.
- A citation names a path as written, from the project root or from the doc's folder. `route` does not check that the path exists, so a citation of a deleted file still matches.
- A cited directory matches every path under it, written as `src/billing/` or as `src/billing`. A bare word with no slash, such as `src`, is prose and matches only a file of that exact name, as in the drift check.
- `--paths` takes the arguments up to the next flag, so give `root` before it. The paths are project-relative.
- `--base <ref>` adds the paths changed since the merge base of `<ref>` and `HEAD`, uncommitted changes included, and the untracked files. That is the set `review.sh` inspects, except that a deleted path, and a renamed file's old path, stay in. Git's empty tree as `<ref>` is its own base, so a first commit can be looked up. Git's paths are taken relative to the root, so a node below the repository's top sees only the changes under it. With `--paths` too, it looks up both.
- `route` writes nothing. It exits 0 whatever it finds, and prints nothing when no doc cites a given path. A usage error, a root with no `.agent/`, a `--base` it cannot resolve, and a doc it cannot read exit 1 with the next step. `docs.sh` needs `runtime.sh` beside it, as an installed node has.
