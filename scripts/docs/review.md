# review.sh — bounded change review candidates

`review.sh` runs the existing comment gate once. It then reports newly declared helpers absent from configured catalog text, and changed source files without a filename-related changed test. It also reports each changed kept test file, and any files left in the scratch folder. These are prompts for review, not proof of reuse, catalog completeness, coverage, or missing coverage.

```
Usage: review.sh [--base REF] [--root ROOT]
       review.sh --help | --version
```

It exits 0 when inspection completes, even with advisory `REVIEW:` lines. Exit 1 means `comments.sh` blocked. Exit 2 means inspection failed. The empty diff behavior is inherited from `comments.sh`: a base resolving to `HEAD` with a clean tree is an inspection failure, not a clean review.

## Change scope

The inspected set is merge-base(base, `HEAD`) through the current working tree, plus untracked files. Git's empty tree, `4b825dc642cb6eb9a060e54bf8d69288fbee4904`, is taken as its own base, so a first commit can be reviewed whole. It therefore includes committed, staged, unstaged, and untracked work, including additions inside existing files. It does not run `git add` or otherwise modify the index or working files.

Review classifies each path once. It batches tracked paths as literal Git arguments, so spaces and pattern characters are safe. It reads additions for paths that Git quotes in patch headers individually. A staged deletion with a new untracked file at the same path is reviewed as an untracked replacement. Custom test patterns retain the configured grep extended regular expression behavior. The shipped lexical detectors support JavaScript/TypeScript, Python, Ruby, Go, and shell source files under configured source roots. JavaScript and TypeScript catalog candidates are limited to explicit `export` declarations. The scan does not inspect or prohibit imports, including extensionless ones. Python considers top-level public functions, Go exported functions or methods, Ruby methods, and shell function declarations. Other languages remain outside this advisory detector rather than being guessed at.

## Findings

Each advisory is one line:

```
REVIEW: CODE PATH MESSAGE
```

- `CATALOG_CANDIDATE` means a newly added supported helper declaration was not found as fixed text in the configured catalogs, or no catalog was available. Test files are scanned too, wherever `TEST_PATH_RE` matches them, inside a source root or not: an exported helper or fixture added there draws the same candidate, worded as a test helper. The test cases themselves are skipped by name (`test…`, Go's `Test`, `Benchmark`, `Example`, and `Fuzz` functions, and `setup`/`teardown`), and shell test files are skipped because shell has no export to tell a helper from a script's own function.
- `TEST_COVERAGE` means no changed test filename contains the changed source file's basename. A related filename suppresses the candidate but does not prove that the test exercises the change. When no test file changed at all, the message asks for a scratch test or the name of the kept test that covers the change.
- `TEST_KEPT` means an added or modified file was classified as a test and sits outside `SCRATCH_DIR`. It asks which rule the test protects that no kept test protects, because proof of work belongs in a scratch test that is deleted afterwards. A deleted test file draws nothing. These lines print after the catalog and coverage candidates.
- `DOC_ROUTE` names a routed doc that cites a path the change touched, with the cited paths, one line per doc. It comes from `docs.sh route --base` on the same merge base, so it needs `docs.sh` beside `review.sh` and a `.agent/docs/` folder; without them it prints nothing. A doc the change itself edited is left out. It asks for a re-read, and an edit only where the change makes the doc wrong.
- `SCRATCH_LEFT` means regular files remain under `SCRATCH_DIR`, at any depth and whether or not Git ignores them. It is one line whose path is the folder and whose message starts with the file count.

Changed paths under `SCRATCH_DIR` are left out of `CATALOG_CANDIDATE`, `TEST_COVERAGE`, and `TEST_KEPT`, so an unignored scratch file never reads as a kept test or a helper. The comment gate chooses its files on its own, so it still reads a scratch file that Git does not ignore.

`MAX_FINDINGS` bounds the ordinary candidate lines, and `SCRATCH_LEFT` is not one of them. When more candidates exist, one additional `FINDINGS_TRUNCATED` line reports exactly how many were omitted, so bounded output cannot look like a complete clean review. The comment gate's own output and blocking decision are unchanged and remain authoritative.

## Configuration

`review.conf` is plain, non-executed `KEY=value`. The first value wins.

- `SOURCE_ROOTS=src` is a space-separated list of project-relative roots.
- `TEST_PATH_RE=...` is an extended regular expression for test paths. It decides which changed files count as tests for `TEST_COVERAGE` and `TEST_KEPT`, and which files are scanned for test helpers. Test classification excludes `.md`, `.markdown`, and `.mdx` paths regardless of extension case or the configured expression.
- The default recognizes conventional test filenames with code extensions, such as `panel.spec.ts`, `test_panel.py`, `panel_test.go`, and `PanelTest.java`, plus `.bats` files. It also recognizes Node's JavaScript and TypeScript test tree and Cargo's integration targets under `tests/`. [Node test discovery](https://nodejs.org/api/test.html#running-tests-from-the-command-line), [Cargo integration tests](https://doc.rust-lang.org/cargo/reference/cargo-targets.html#integration-tests).
- The current default replaces the previous default in stored configurations and preserves any alternatives appended to it. Patterns with numeric backreferences retain their original grouping. Set `TEST_PATH_RE` for other conventions used by your test runner.
- `CATALOGS=auto` discovers `.agent/docs/*catalog*.md`. Otherwise it is a space-separated list of project-relative catalog paths.
- `MAX_FINDINGS=20` caps ordinary candidate lines and must be a positive whole number. `0` is invalid rather than meaning “hide every finding.”
- `SCRATCH_DIR=tmp/scratch` is the project-relative folder for throwaway tests. An absolute path, or one with a `..` part, is refused with exit 2. An empty value names no scratch folder: `SCRATCH_LEFT` stops, no path is left out, and `TEST_KEPT` still prints.

Configuration lists intentionally do not encode paths containing spaces. Such paths are supported for changed files, while projects needing spaced source roots or catalog paths should choose a stable unspaced parent/root.
