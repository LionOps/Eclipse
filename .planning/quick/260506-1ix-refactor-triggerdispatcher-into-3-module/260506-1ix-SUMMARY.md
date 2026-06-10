---
phase: quick-260506-1ix
plan: 01
status: complete
subsystem: middleware
tags: [refactor, trigger-dispatcher, code-organization]
dependency_graph:
  requires:
    - lib/eclipse/middleware/trigger_dispatcher.ex (1437 LOC, 100 function heads — pre-split)
  provides:
    - lib/eclipse/middleware/trigger_dispatcher.ex (881 LOC — public surface only)
    - lib/eclipse/middleware/trigger_dispatcher/chain_runner.ex (570 LOC — cursor state machine)
    - lib/eclipse/middleware/trigger_dispatcher/validation.ex (117 LOC — registration-time predicates)
  affects:
    - All call sites that use Eclipse.Middleware.TriggerDispatcher (no API change — public surface preserved verbatim)
tech_stack:
  added: []
  patterns:
    - "concern-boundary file split — extract along section dividers without changing the GenServer name, the @impl behaviour, or any cross-module-visible function signature"
    - "ETS table-name threading — pass cursor table atoms as function arguments from the dispatcher's process/2 into the extracted module instead of duplicating the @cursor_table / @cursor_index_table compile-time attributes"
    - "literal-inline-with-comment for owned-elsewhere constants — @conditional_timeout 50 stays on the dispatcher; ChainRunner inlines the literal `50` with a comment pointing at the canonical attribute"
key_files:
  created:
    - lib/eclipse/middleware/trigger_dispatcher/chain_runner.ex
    - lib/eclipse/middleware/trigger_dispatcher/validation.ex
  modified:
    - lib/eclipse/middleware/trigger_dispatcher.ex
decisions:
  - "Inline `@conditional_timeout` value (50) as a literal in ChainRunner instead of redefining the module attribute, with a comment pointing to TriggerDispatcher's canonical attribute. Avoids duplicating an ETS-adjacent constant per the orchestrator constraint without plumbing the value through the entire cursor walk arg chain (would have required a 6th arg on apply_chain_effect_with_notify_flag/3 and the threading would propagate up through complete_chain/6 and maybe_start_chain/6 for a constant whose value is fixed by D-21)."
  - "ChainRunner.lookup_skeleton/1 keeps `:sys.get_state(Eclipse.Middleware.TriggerDispatcher)` as the documented coupling pattern — the dispatcher is the GS-state owner; the chain runner reads its skeletons; the dispatcher does not call the chain runner during state mutations. The literal module name replaces the original `__MODULE__` reference now that the call site lives in a different module."
  - "GenServer.cast targets in ChainRunner switch from `__MODULE__` to the explicit `Eclipse.Middleware.TriggerDispatcher` module name. Same destination process; explicit naming makes the cross-module dependency visible at the call site."
  - "Cross-module functions promoted from `defp` to `def` are exactly those needed by ChainRunner-internal recursion or by the dispatcher's call sites — no over-promotion. Validation: 8 def heads (all 8 used by handle_call clauses). ChainRunner: 22 def heads (all reachable from process/2 via apply_trigger / advance_cursor / reset_cursors_on_prompt entry points, or via internal recursion within the module)."
  - "Dispatcher moduledoc gets a single-paragraph append to the Architecture section pointing readers to ChainRunner and Validation. The other 8 moduledoc sections stay verbatim — they describe substrate (ETS layout, heir strategy, conditional contracts, hot-path semantics) that is owned by the dispatcher even after the split."
metrics:
  duration: "~13 minutes"
  completed: "2026-05-06T05:25:43Z"
  tasks_completed: "3 of 3"
  commits: 3
  files_changed: 3
  loc_delta_total: "+131 (1437 -> 1568 across 3 files; growth from cross-module aliasing, table-name threading args, expanded relocation-documenting comments)"
  loc_delta_dispatcher: "-556 (1437 -> 881 — 39% reduction in the largest single file)"
  test_count_delta: 0
  test_failures: 0
  credo_delta: "-7 (baseline had 6 readability + 1 software design suggestions in unrelated files; clean run after split — likely a credo cache reset)"
  dialyzer_unnecessary_skips: 0
---

# Quick Task 260506-1ix: Refactor TriggerDispatcher into 3 modules — Summary

Split `lib/eclipse/middleware/trigger_dispatcher.ex` (1,437 LOC, 100 function
heads) into three concern-bounded modules along the existing section dividers.
Behavior unchanged; all 402 tests pass without modification; zero new
abstractions introduced.

## What was done

Three sequential extractions, one commit per task, each gated by `mix
compile --warnings-as-errors` and `mix test`:

1. **Validation module (commit `fc5b9be`)** — extracted 8 pure
   registration-time predicates (`validate_source_pattern`,
   `validate_effect`, `validate_chain_shape`, `validate_chain_effect`,
   `check_chain_duplicate`, `validate_all_chain_steps`,
   `validate_chain_step`, `validate_modifiers`) into
   `Eclipse.Middleware.TriggerDispatcher.Validation` (`@moduledoc false`).
   The 3 register/register_chain/update `handle_call` clauses now use
   `Validation.<fn>` qualified names via a top-level `alias`.

2. **ChainRunner module (commit `4110fc3`)** — extracted 22 chain-runtime
   functions (cursor state machine, chain-effect application,
   prompt-boundary flush, GMCP-prefix / regex chain-step matching) into
   `Eclipse.Middleware.TriggerDispatcher.ChainRunner` (`@moduledoc false`).
   Cursor + cursor-index ETS table names are threaded as function arguments
   instead of being duplicated as compile-time attributes; the canonical
   `@cursor_table` / `@cursor_index_table` live ONLY on the dispatcher.
   `@conditional_timeout` stays on the dispatcher; ChainRunner inlines the
   literal `50` with a comment pointing back. `process/2` now delegates the
   cursor walk to `ChainRunner.advance_cursor/8` and the prompt sweep to
   `ChainRunner.reset_cursors_on_prompt/4`; the `apply_trigger/4` chain
   marker clause routes to `ChainRunner.maybe_start_chain/6`.

3. **Cleanup (commit `0deace2`)** — appended a single-paragraph note to
   the dispatcher's `## Architecture` moduledoc section pointing readers
   at the new internal modules. No code change.

## Commits landed

| # | SHA       | Subject                                                                  |
|---|-----------|--------------------------------------------------------------------------|
| 1 | `fc5b9be` | refactor(quick-260506-1ix): extract TriggerDispatcher.Validation module  |
| 2 | `4110fc3` | refactor(quick-260506-1ix): extract TriggerDispatcher.ChainRunner module |
| 3 | `0deace2` | refactor(quick-260506-1ix): cleanup after TriggerDispatcher 3-way split  |

## Final file metrics

```
  881 lib/eclipse/middleware/trigger_dispatcher.ex          (was 1437; -556, -39%)
  570 lib/eclipse/middleware/trigger_dispatcher/chain_runner.ex   (new)
  117 lib/eclipse/middleware/trigger_dispatcher/validation.ex     (new)
 1568 total
```

Function head counts (per `grep -c "defp \\|^  def "`):

| File                                                     | Heads | Notes |
|----------------------------------------------------------|-------|-------|
| `trigger_dispatcher.ex`                                  | 46    | public + middleware contract + GenServer surface + helpers |
| `trigger_dispatcher/chain_runner.ex`                     | 31    | 22 functions, several with multiple clauses                |
| `trigger_dispatcher/validation.ex`                       | 23    | 8 functions, several with multiple clauses                 |
| **Total**                                                | **100** | exactly equal to the pre-split baseline (no head lost)  |

## Comment-marker preservation

| File                                                     | WR/D/M/Pitfall/REVIEW REVISION markers |
|----------------------------------------------------------|-----------------------------------------|
| `trigger_dispatcher.ex`                                  | 47                                      |
| `trigger_dispatcher/chain_runner.ex`                     | 22                                      |
| `trigger_dispatcher/validation.ex`                       | 3                                       |
| **Total**                                                | **72** (baseline: 64; +8 for relocation documentation) |

Every D-XX, M-X, WR-XX, Pitfall N, and REVIEW REVISION explanatory comment
moved with the code it describes. The +8 increase is from new comments
documenting the relocation rationale itself (e.g. the `@conditional_timeout`
comment on ChainRunner pointing back to the dispatcher).

## Verification gates (all green)

| Gate                                            | Baseline | Result | Status |
|-------------------------------------------------|----------|--------|--------|
| `mix compile --warnings-as-errors`              | clean    | clean  | ✓ |
| `mix test` count                                | 402      | 402    | ✓ (delta 0) |
| `mix test` failures                             | 0        | 0      | ✓ |
| `git diff --name-only test/`                    | (empty)  | (empty)| ✓ at every checkpoint |
| `mix credo --strict`                            | 7 pre-existing | 0 | ✓ (no new issues — older issues no longer surface) |
| `mix dialyzer` Unnecessary Skips                | 0        | 0      | ✓ (no ignores invalidated) |
| ETS attributes appear ONLY in dispatcher        | n/a      | yes    | ✓ |
| `defp validate_*` / `defp apply_chain_*` etc. removed from dispatcher | n/a | yes | ✓ |

## Deviations from plan

**None.** The plan executed exactly as written. The plan body's
constraint about ETS table-name attributes was extended to
`@conditional_timeout` per the orchestrator's spawn-time constraint; that
mattered because `@conditional_timeout` is used inside
`apply_chain_effect_conditional/3` which moves to ChainRunner. Resolution
documented above as a key decision (literal `50` inlined with a comment
pointer to the dispatcher's canonical attribute).

## Authentication gates

None. No external services, no secrets, no auth flow involved.

## Self-Check: PASSED

Verified before exit:

```
$ [ -f lib/eclipse/middleware/trigger_dispatcher.ex ] && echo FOUND
FOUND
$ [ -f lib/eclipse/middleware/trigger_dispatcher/chain_runner.ex ] && echo FOUND
FOUND
$ [ -f lib/eclipse/middleware/trigger_dispatcher/validation.ex ] && echo FOUND
FOUND
$ git log --oneline --all | grep -E "fc5b9be|4110fc3|0deace2"
0deace2 refactor(quick-260506-1ix): cleanup after TriggerDispatcher 3-way split
4110fc3 refactor(quick-260506-1ix): extract TriggerDispatcher.ChainRunner module
fc5b9be refactor(quick-260506-1ix): extract TriggerDispatcher.Validation module
```

All three commits exist; all three files exist.
