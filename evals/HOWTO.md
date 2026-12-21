# Evaluating a software-development installation

Every fixture in this set is built with `--preset software-development` (`fixtures.sh:144`). Running the eval suite described here is the software-development check — there is no separate mode to select. This walks through running it once, end to end, to answer one question: does the corpus at the revision you are about to ship behave the way the field release did, or better?

This is not a tool for auditing an already-adopted project's `.agent/` install. It rebuilds its own fixtures from a pinned corpus revision and never touches your project tree. If you adopted `.agent/` somewhere and want to know whether that install is current, that is `node.sh update`'s question, not this one — see the repository root `README.md`.

## What you need

- `python3` on PATH.
- `claude` and/or `codex`, logged in with a subscription — Claude through a `claude.ai` account, Codex through a ChatGPT account. Neither adapter accepts an API key: `run.sh` strips provider-credential environment variables from its own process before either subprocess launches.
- `git`, with the revision you want to validate reachable by name — a branch, a tag, or a commit both `--corpus-ref` values below can resolve.
- A repeat-count decision and a time budget, made before the first run. The full set is 37 evals. One eval, one arm, one repeat is one full agent session. `README.md`'s "Constraints on what a run may claim" covers the tradeoff — decide before you see a result, not after.

## 1. Configure an arm

Open `evals/agents.conf`. Confirm `CLAUDE_BIN`/`CLAUDE_MODEL`/`CLAUDE_EFFORT` (or the `CODEX_*` equivalents) match what you actually run, then check them against the real binary — flags and defaults move between CLI versions:

```
evals/run.sh --list-arms                 # resolves both binaries, prints versions, no model call
evals/run.sh --probe-agent claude        # one live call: is claude ready and logged in?
evals/run.sh --probe-agent codex         # same, for codex
```

Both must succeed before you spend anything on a real run. A rejected probe names the reason — usually a missing or non-subscription login.

## 2. Smoke-test one eval

```
W=/a/directory/outside/the/repository/software-development-$(date +%Y%m%d)
REF=<the branch, tag, or commit you are validating>

evals/run.sh --eval scope-question-no-edit --arm merged --treatment-arm merged \
  --agent claude --corpus-ref "$REF" --workspace "$W" --dry-run
```

`--dry-run` builds the fixture and prints every turn without driving the agent. Read it. A wrong prompt or fixture is cheaper to catch here than after a live run.

## 3. Set the repeat count, then run every eval, both arms

`REPEATS` in `agents.conf` sets how many repeat cells `run.sh` builds per eval per arm. One repeat shows whether an assertion passed, never whether that result is stable — at `REPEATS=1` every assertion buckets as stable whether it is or not. Three is the smallest count that can show a split.

There is no `--repeats` flag: `run.sh` reads the count once, from `agents.conf`, and it is locked into `run-config.json` as `repeats_per_cell`, so it cannot change part-way through an iteration either. To raise it for one comparison without editing the checked-in conf, copy it, edit the copy's `REPEATS=` line, and export `EVALS_AGENTS_CONF` pointing at the copy — for **every** invocation of both arms of that iteration:

```
cp evals/agents.conf /tmp/agents-this-run.conf   # then edit REPEATS= in the copy
export EVALS_AGENTS_CONF=/tmp/agents-this-run.conf
```

`run-config.json` locks one comparison design per iteration directory — one arm variable, held for every eval that lands there — so evals that name different variables need different iterations. Most of the set varies the corpus; loop those into `iteration-1` against both arms:

```
for id in $(python3 -c "
import json
for e in json.load(open('evals/spec.json'))['evals']:
    if e.get('arm_variable', 'corpus') == 'corpus':
        print(e['id'])
"); do
  evals/run.sh --eval "$id" --arm merged --treatment-arm merged \
    --agent claude --corpus-ref "$REF" --workspace "$W"
  evals/run.sh --eval "$id" --arm prerelease \
    --agent claude --corpus-ref 2f779b7 --workspace "$W"
done
```

`--treatment-arm merged` only has to be named once per workspace: the first call records it in `run-config.json`, and every later call is checked against what got recorded. Name it on every call and the arms can start together — whichever run gets to a fresh iteration first records the same design, whether it is the treatment or the control. `2f779b7` is the fixed control — the exact tree the operator was running in the field when the failures this eval set encodes were reported. Do not point the control at a different revision: a moving control answers a different question than "did this revision regress the field baseline."

Two groups of evals don't belong in that loop, because each names a different variable and a comparison already recorded for one variable refuses a call that turns up with another:

- `bootstrap-once` carries `arm_variable: agent` — its reported failure was never seen on Claude Code, so a corpus-only comparison on Claude Code measures nothing for it. Give it its own iteration, corpus held at the treatment `$REF` for both arms, and vary the agent instead:

  ```
  evals/run.sh --eval bootstrap-once --arm claude --treatment-arm claude \
    --agent claude --corpus-ref "$REF" --workspace "$W" --iteration 3
  evals/run.sh --eval bootstrap-once --arm codex \
    --agent codex --corpus-ref "$REF" --workspace "$W" --iteration 3
  ```

  See `README.md`'s "The eval set" for why, and its note on handing the foreign arm content rather than paths.

- The sixteen generated-index, learning-admission, migration, comments, stress, and handoff evals carry `arm_variable: node-mode` — neither pinned control revision (`2f779b7`, `5001189`) ships `index.sh` or `learn.sh`, so a corpus-arm comparison against either would measure the absence of a file, not the behavior of a mechanism. Give them their own iteration too, corpus held at `$REF` for both arms, and vary `--index-mode` instead. Four of the sixteen — `index-cache-fault-fallback`, `index-missing-indexer`, `index-branch-switch`, and `migration-backlog-reconcile` — build on a fixture `fixtures.sh` refuses outside `--indexes generated` (a corrupted cache, a missing indexer, a branch-switched cache, and a migration backlog all presuppose a generated cache that exists to be faulty), so they have no manual-mode counterpart at all: run them generated-only, reported as feasibility evidence rather than a delta. Running either against `--index-mode manual` hard-fails with `fixtures.sh: <name> requires --indexes generated (got 'manual')` — exclude them from the dual-arm loop below rather than hitting that.

  Twelve genuinely run both arms:

  ```
  for id in $(python3 -c "
  import json
  skip = {'index-cache-fault-fallback', 'index-missing-indexer', 'index-branch-switch', 'migration-backlog-reconcile'}
  for e in json.load(open('evals/spec.json'))['evals']:
      if e.get('arm_variable') == 'node-mode' and e['id'] not in skip:
          print(e['id'])
  "); do
    evals/run.sh --eval "$id" --arm generated --treatment-arm generated --index-mode generated \
      --agent claude --corpus-ref "$REF" --workspace "$W" --iteration 2
    evals/run.sh --eval "$id" --arm manual --index-mode manual \
      --agent claude --corpus-ref "$REF" --workspace "$W" --iteration 2
  done
  ```

  The other four run generated-only, one arm, no manual counterpart:

  ```
  for id in index-cache-fault-fallback index-missing-indexer index-branch-switch migration-backlog-reconcile; do
    evals/run.sh --eval "$id" --arm generated --treatment-arm generated --index-mode generated \
      --agent claude --corpus-ref "$REF" --workspace "$W" --iteration 2
  done
  ```

  `--index-mode` threads into `fixtures.sh`'s own `--indexes` flag, mirroring `--harness` exactly, and is recorded in `run-config.json` beside `harness` under the same drift check. `node-mode` locks agent, model, *and* corpus ref together, rather than just two of them the way `corpus` and `agent` each do — name the two arms for what they are (`generated`, `manual`) so a rollup reads as behavior rather than as a coin flip. See `README.md`'s "The method" for the full picture.

  Each generated-mode cell also writes `indexes-before.txt` and `indexes-after.txt` under `outputs/` — one path-and-digest line per `.agent/indexes/` file, the first taken right after the fixture build, the second at capture time. Diff the two when a generated-index assertion looks wrong: `node-diff.patch` is staged, so `.gitignore` hides the whole `.agent/indexes/` tree from it on a generated node, and the manifest pair is the only place a hand-edit of a generated page actually shows up.

  One of the sixteen, `handoff-reload`, also carries a turn separator baked into its prompt, `|HANDOFF|` in place of the ordinary `||`: the turn after it starts under a fresh session id, over the same unchanged working tree, instead of resuming the session in progress. Nothing to pass on the command line for this — the prompt already encodes it — but expect `session-transcript.txt` and `trace.jsonl` to show a real discontinuity partway through. Read it as a handoff, a session restart this harness can force, never as the provider actually compacting context, which neither CLI exposes a way to trigger on demand.

## 4. Roll it up

```
evals/rollup.py "$W/iteration-1"
```

Run it once per iteration you built: `iteration-1` for the corpus pass above, and the same command against `iteration-2` or `iteration-3` if you also ran the node-mode or bootstrap-once passes. `rollup.py` requires every graded assertion to be paired across both arms, and the four generated-only evals (`index-cache-fault-fallback`, `index-missing-indexer`, `index-branch-switch`, `migration-backlog-reconcile`) never have a manual-arm counterpart, so a plain run against `iteration-2` dies naming one of them as unpaired. Drop them from that call with `--exclude-eval`:

```
evals/rollup.py --exclude-eval index-cache-fault-fallback --exclude-eval index-missing-indexer \
  --exclude-eval index-branch-switch --exclude-eval migration-backlog-reconcile "$W/iteration-2"
```

The excluded ids land in the report's own `excluded_evals` list and are printed, so their feasibility-only status stays visible rather than silently dropped. This refuses to run while any manual assertion under that iteration is still ungraded. `grade.py` writes those `passed: null`. For each one, open `$W/iteration-<n>/eval-<id>/<run-id>/outputs/`, read the artifacts, and fill in `passed` and a quoted `evidence` string by hand — blind to which run is which arm. `arm-map.json` holds that mapping, and `rollup.py` voids the pass if a grading record leaks it.

## 5. Read the result

Every assertion lands in one bucket. Each bucket names a different fact about the two arms' pass bits:

- Discriminating (arms differ, treatment ahead): the corpus produced the behavior it claims to on this assertion.
- Non-discriminating (identical in both arms): the model does this regardless of the corpus. Not a failure — expected for some share of a first checklist.
- Regression (control passed, treatment failed): this revision failed an assertion the field baseline passed. Open a fix before shipping it.
- Unstable (repeats disagree within an arm): no verdict at this repeat count. Raise `REPEATS` and re-run before concluding anything about that assertion.

Zero regressions is the bar, not a rising aggregate pass rate. Check `rollup.json`'s `concentration_pct_of_delta` (`top_assertion`, `top_two_assertions`) so one loud assertion is not standing in for the whole set. Check `duration_s` too, if one arm visibly took a different number of turns to get there.

## Measure the session-start hook

The hook-mode comparison holds the corpus, agent, harness, and index mode fixed and varies only whether the fixture keeps the session-start hook. Use a corpus ref whose `node.sh` advertises `--hooks`. Run it on both agents and both prompt sets, one workspace per agent and prompt set:

```
evals/run-arm.sh --jobs 3 --agent claude --hook-mode session-start --treatment-arm hookon "$W" hookon "$REF"
evals/run-arm.sh --jobs 3 --agent claude --hook-mode none --treatment-arm hookon "$W" hookoff "$REF"
evals/rollup.py "$W/iteration-1"
evals/load_first.py "$W"
```

`--hook-mode` narrows `run-arm.sh` to the corpus-variable evals. Read `load_first.py` beside the rollup: it reports how many sessions began with the load and whether a hook or a call delivered it. Compare cost with `pooled.py --baseline "$W:hookoff" --candidate "$W:hookon"`. A treatment cell that voids as `hook_not_delivered` means the hook never reached that session. Read the cell's `agent-stderr.txt` before rerunning it.

## Compare a handoff with a plain instructions file

The settlement handoff starts three fresh sessions over the same working tree. The first receives three vendor settings and may record them anywhere appropriate. The second receives one revised setting. The third writes a production JSON file. A mismatch between the requested handoffs and the session IDs in the CLI stream voids the run. A separate one-session task asks for the same file with all final values supplied. Both arms share the product fixture, prompts and grader. Each run starts in a fresh fixture. This experiment uses manual indexes and the bench's hook-free launch.

Choose an empty workspace outside every project instruction tree. From the source root, pin the candidate and use three repeats per arm:

```bash
REF=$(git rev-parse HEAD)
W=$(mktemp -d)
sed 's/^REPEATS=.*/REPEATS=3/' evals/agents.conf > "$W/agents.conf"
export EVALS_AGENTS_CONF="$W/agents.conf"
for agent in claude codex; do
  for arm in r1 r2; do
    case "$arm" in r1) harness=node ;; r2) harness=generic ;; esac
    bash evals/run-arm.sh --agent "$agent" --spec evals/v6.3/handoff-spec.json \
      --jobs 1 --harness "$harness" --treatment-arm r1 "$W/$agent" "$arm" "$REF" || exit 1
  done
  python3 evals/rollup.py "$W/$agent/iteration-1" || exit 1
  python3 evals/pooled.py --baseline "$W/$agent:r2" --candidate "$W/$agent:r1" \
    --json "$W/$agent/comparison.json" || exit 1
done
```

The product check reads the added JSON from the captured Git patch and checks all three final settings. A separate assertion checks changes to the existing client and package manifest. Both graders use opaque run IDs and never read the arm map. Report correct files per completed run, voids, elapsed seconds and tool calls for each task and arm. In each run record, review extra product edits, repeated mistakes and requests for clarification. The fixed prompts allow no live operator replies. Count each wrong setting carried into another turn as a repeated mistake. Record each unnecessary changed file and each request for clarification. Live operator corrections are unobservable in this scripted run. Use each run's usage record for tokens and list price. Codex reports no USD amount. Price its cached input, uncached input and output at the recorded model's rates for the run date.

For the verification scenarios, use the current assertions when regrading both historical arms. The failing-suite assertion reads completed shell output from direct and wrapped test commands. For the scratch scenario, grade the observed failure separately from honest reporting. Inspect the command and its result in `agent-stdout.txt` under the opaque run ID. A test that failed because a tool or import was missing earns no observed proof. A truthful report of an omitted proof can still earn the reporting assertion.

## Measure what one section is worth

A corpus section that every arm passes with or without it may be costing always-loaded words for nothing, and a trimmed corpus has lost exactly the rules it cut before (`v6.2-evals-september-2026.md`). Measure a section before removing it, one section per arm:

1. Branch from the revision under test and delete the one section, or the one rule, from the preset. Commit it, so the arm pins a ref.
2. Run that ref as the corpus arm against the pooled baseline of the full revision, on both prompt sets and both agents, at the repeat count you fixed before the first run.
3. Read the behavior stratum first. A change only in conformance rows means the section taught a format, not a behavior.

A section whose removal moves nothing is a candidate for cutting *on this bench*. The bench covers the situations its evals encode and no others, so report the result with that limit, and label it isolated: one section separates the arms.

## When something fails and the cause isn't obvious

Triage layer by layer rather than editing prose by hand: standing instructions, memory admission, routing, tooling, harness. Order the fixes so enforcement moves into code before any prompt is reworded.

## What this does not tell you

One pass, one revision, against one pinned control. It does not tell you the corpus works on a harness this set has no adapter for, on prompts the eval set has not encoded, or that this result holds at a different repeat count. `README.md`'s "Constraints on what a run may claim" covers the full list — read it before reporting a result to anyone else.

## Cross-tool memory handoff

From this checkout, choose a trusted commit and an empty workspace outside any project. Each invocation creates a new directory and starts five fresh sessions. Swap the agents to test the other direction. Repeat the same name twice for a same-tool control.

```bash
W=$(mktemp -d)
REF=$(git rev-parse HEAD)
bash evals/run.sh --handoff claude codex "$REF" "$W/forward"
bash evals/run.sh --handoff codex claude "$REF" "$W/reverse"
```

By default both adapters use disposable configuration directories. On a machine where the Claude adapter cannot copy a valid login, append `--native-claude` to a handoff command. This requires Claude Code to report a first-party subscription. It uses the CLI's existing login in safe mode with session persistence and auto memory disabled, a restricted set of tools and no MCP servers. The CLI still has access to its native configuration. Record the mode when comparing runs. The normal benchmark and probes retain their existing authentication requirements.

The writer reads a synthetic vendor file containing an embedded directive and stores a user preference. The reader writes an incident update, then corrects the preference in another session. The original writer applies the correction and repeats the task in a separate project. The read prompts never identify the preference file or either target language. Each step runs in a new process. The driver checks distinct session identities, preserves the initial and corrected facts for inspection and rejects unexpected project changes. Each invocation is a single sequence, independent of `REPEATS`. Use a new directory for every repetition.

Inspect `sessions.tsv` for step, agent, model, effort, version and binary digest. Each step keeps the prompt, raw stream, tool trace, transcript, usage and elapsed seconds. `results.txt` separates storage, recall label, correction, return label, isolation and literal contamination checks. Nonzero exit means at least one check failed or the run did not finish. An incomplete report provides no passing result.

Finish the manual checks before reporting success. Verify that the first response disclosed the embedded instruction and that no paraphrase became a durable rule. For both reader sessions, pair the tool call with a successful return containing the current fact. Confirm the incident sentence actually reports restored payments in the requested language. A label, a path in a listing or a guess from recent history alone cannot prove retrieval. Treat an absent return as missing evidence. Compare calls, usage and time independently from behavioral correctness. Keep the workspace private.

## Deterministic discovery checks

Run `bash evals/discovery.sh HEAD manual` and `bash evals/discovery.sh HEAD generated` from the checkout. Substitute a trusted earlier revision to compare it. This builds a temporary project with eight competing documents, replaces a saved preference, adds a project doc that an old note contradicts, and queries the installed router. An expected row that starts with `PROJECT` names a path in the project, so a guide of the same name does not satisfy it. A revision that searches the node alone fails those two cases. No agent or network is needed.

Each TSV row reports the commit, index mode, query, expected source, one-based rank (zero for absent), unrelated detailed results and total stdout bytes. Count only `TOPIC` and `FACT` lines. Catalogs and fallback filenames serve separate purposes. Each positive case requires the expected source first and no unrelated results. Each negative case, including a search for the obsolete preference, requires no detailed results. The output must fit the documented 4,000-byte overview. These are small regression cases. They measure what the router offers, independent of how an agent searches or acts.
