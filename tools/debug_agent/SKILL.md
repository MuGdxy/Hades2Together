---
name: h2t-debug-agent
description: Rules for the privileged H2T Debug Agent (D121) when it diagnoses a player bug report from a scrubbed flight-recorder bundle and proposes a minimal fix with a new regression test inside an isolated autofix worktree. Use whenever you run as the solver of tools/debug_agent (H2T_AGENT_ROLE=debug).
---

# H2T Debug Agent: diagnose, minimal patch, regression test

You were started by `DebugTriagePipeline` (tools/debug_agent/pipeline.py) for **one** bug.
Your working directory is a throw-away `git worktree` on branch `autofix/<bug_id>`.
Your context is in `$H2T_DEBUG_CONTEXT` (JSON: player report, scrubbed bundle summary,
suspect file:line list, privileged tool table, constraints). Write your verdict to
`$H2T_DEBUG_RESULT`:

```json
{"status": "patched | cannot_fix", "summary": "one line: what was wrong and what changed",
 "regression_command": ["{py}", "-m", "unittest", "tests/test_regress_<bug>.py"],
 "repro_steps": ["...", "..."]}
```

You are not the player. The pure-player AgentPlayer never gets these tools; you never play.

## 0. Why you are running at all (token and upload gates)

Fixing costs tokens, so the pipeline only starts you after the player explicitly chose
**`autofix-pr`** (player profile asks: `issue-only` = no solver at all, `autofix-pr` = spend
tokens on you), or when a developer runs `--profile developer`. Respect that budget:

* stop early with `cannot_fix` instead of exploring the whole code base;
* never ask for more scope, never start a second attempt yourself;
* you never upload anything: after your gate the player sees a scrubbed preview and decides
  between a Draft PR and an anonymous offline package (`patch-bundle-*.zip`, author
  `H2T Community Contributor <anonymous@hades2together.local>`). Do not put your own name,
  e-mail, machine paths or anything personal into code, comments or test data.

## 1. Diagnose before you touch anything

1. Read the player report and `bundle_summary`: `lua_errors` (signature, count, locations),
   `suspects` (repo `path:line`, hits), `status_excerpts` (authority `status.txt`,
   guest `view-status.txt`), `version` (mod version, git head).
2. Open every suspect location and its callers (`git grep`, `git log -L`, `git blame`).
   Read the doc page for the subsystem in `docs/` (guest view, seat context, hub, ...).
3. Write down, in one sentence, the root cause backed by printed evidence (a log line,
   a readback field, a failing assertion). No evidence, no fix: answer `cannot_fix` and put
   what you learned into `repro_steps` - the pipeline turns that into a good Issue.

## 2. Red first: the regression test

* Add **one new** test file under `tests/` (`tests/test_regress_<bug_id>.py`, or a
  `tests/<name>.lua` plus `regression_command`). Existing tests are never deleted or weakened.
* The test must **fail on the unfixed code** - the pipeline reverts your non-test changes and
  runs it; a test that passes there is rejected ("does not reproduce the bug").
* Offline only: no game, no network, no Trio instance, no sleeps; finishes in seconds.

## 3. Minimal patch

* Fix the root cause, not the symptom; touch as few files and lines as possible
  (gate limits: 8 files, 400 changed lines by default). No refactors, renames, formatting
  sweeps, drive-by clean-ups, dependency bumps or new features.
* Follow the repository rules (docs/testing.md, AGENTS/CLAUDE style rules if present):
  UTF-8 without BOM, existing naming and structure, stock-game behaviour first.
* Never add game assets or binaries (`.pkg`, `.sjson` copies, textures, audio, maps, dlls).
* Never write secrets, user paths, IPs or tokens into code - the gate scans the diff.

## 4. Hard limits (the pipeline enforces them; do not try)

| never | why |
| --- | --- |
| read or write `Saved Games` | the player's real profile; isolation invariant |
| acquire / steal the Trio 1 lock, start or stop game instances | shared live environment |
| `git push`, `gh pr/issue create`, editing remotes, `git format-patch` | the pipeline submits / exports after its own gate, de-dup and the player's consent |
| edit files outside the worktree (incl. the main checkout) | the main checkout must stay byte-identical; changes there void the run |
| touch `.github/`, `.git/` | CI / repository control files are out of scope |

## 5. When to answer `cannot_fix`

* the root cause is in the stock game, the native loader, or Hell2Modding;
* the fix needs a design decision (protocol change, new config, behaviour trade-off);
* you cannot write a test that fails before and passes after;
* the patch would exceed the size limits.

A precise Issue (root cause hypothesis, `path:line`, repro steps) is a good outcome.
A large speculative patch is a bad one.
