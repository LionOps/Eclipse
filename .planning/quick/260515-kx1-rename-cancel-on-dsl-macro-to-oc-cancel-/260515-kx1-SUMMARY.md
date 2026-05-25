---
phase: quick-260515-kx1
plan: 01
type: execute
wave: 1
status: complete
requirements:
  - QUICK-KX1
files_modified:
  - lib/eclipse/plugin.ex
  - test/eclipse/pattern_macro_test.exs
  - test/eclipse/plugin_test.exs
  - test/support/test_plugins.ex
files_modified_untracked:
  - lib/eclipse/plugins/uat/chain_controls.ex  # .gitignored UAT plugin; one call site renamed for compile
commits:
  - hash: 54d16b6
    message: "refactor(quick-260515-kx1): rename cancel_on DSL macro to oc_cancel_on"
metrics:
  duration_minutes: ~4
  tests_total: 470
  test_properties: 2
  tests_excluded: 3
  tests_failed: 0
  net_new_tests: 0
  compile_warnings: 0
---

# Quick 260515-kx1: Rename `cancel_on` DSL Macro to `oc_cancel_on` — Summary

**One-liner:** Renamed the user-facing chain-level cancel-pattern decorator from `cancel_on` to `oc_cancel_on` to align with Eclipse's `oc_` bigram-prefix convention; internals (`:eclipse_cancel_on` accumulator, `%Eclipse.Chain{cancel_on: ...}` struct field, `:cancel_on` cancellation reason atom, internal helpers) preserved.

## What Was Done

A mechanical, surface-only rename of the last bare-name DSL macro in `Eclipse.Plugin` that lacked the `oc_` prefix. Mirrors the existing `oc_match` / `oc_then` / `oc_then_maybe` shape and enforces the convention documented in `CLAUDE.md` (Conventions section) and project memory `project_oc_bigram_prefix`.

### `lib/eclipse/plugin.ex` (16 edits, all in one file)

- **Macro definitions (3):** `defmacro cancel_on(spec)` / `(_spec, _flag_or_opts)` / `(_spec, _flag, _value)` → `defmacro oc_cancel_on(...)`. Bodies unchanged — the arity-1 form still passes the internal `:eclipse_cancel_on` accumulator atom to `emit_decorator/4`; the arity-2/-3 forms still raise via `@cancel_on_spec_opts_forbidden_phrase`.
- **`__using__/1` import list:** `cancel_on: 1, cancel_on: 2, cancel_on: 3` → `oc_cancel_on: 1, oc_cancel_on: 2, oc_cancel_on: 3`. The surrounding comment was updated to quote the new error-text phrase (`"oc_cancel_on takes no spec-opts"`).
- **Error-phrase module-attribute values (2):** `@cancel_on_length_n_required_phrase` and `@cancel_on_spec_opts_forbidden_phrase` — string values now start with `"oc_cancel_on …"`. Attribute names themselves unchanged (they're internal).
- **Orphan-detection `CompileError` description:** two backticked `` `cancel_on` `` tokens → `` `oc_cancel_on` ``.
- **Length-1 `CompileError` body:** `"has a cancel_on decorator"` → `"has an oc_cancel_on decorator"` (a/an grammar correction for vowel-sound).
- **`cancel_on_entry!/1` error body:** `"cancel_on expects {source, pattern} …"` → `"oc_cancel_on expects {source, pattern} …"`. The helper function name itself stays `cancel_on_entry!` (internal).
- **Macro `@doc` block:** seven references to `cancel_on` rewritten to `oc_cancel_on` (description of user-facing API).

### `test/support/test_plugins.ex` (2 edits)

Lines 546–547: two `cancel_on({:line, …})` call sites in the `TestPluginChainCancelOn` fixture → `oc_cancel_on({:line, …})`. The fixture's surrounding `@doc` narrative ("Two cancel_on declarations compose as OR …") and the `name: :test_plugin_chain_cancel_on` atom were left untouched per plan scope (narrative vs. surface).

### `test/eclipse/pattern_macro_test.exs` (8 call sites + 3 regex assertions)

The entire `describe "Phase 6.1 — cancel_on compile-time"` block (lines 700–896): every macro call site inside `Code.eval_string("""…""")` heredocs and `assert_raise CompileError, fn -> … end` bodies migrated to `oc_cancel_on`. Three error-regex assertions retargeted from `~r/cancel_on …/` to `~r/oc_cancel_on …/`. Describe/test names, the `chain.cancel_on` struct-field assertions (`assert length(chain.cancel_on) == 2`, `Enum.map(chain.cancel_on, …)`), and the narrative `# …` comments were left untouched — they describe the struct field / concept, not the DSL surface.

### `test/eclipse/plugin_test.exs` (1 call site + 1 regex assertion)

The IN-01 orphan test: line 295 regex `~r/cancel_on.*no \`oc_match\` chain root/s` → `~r/oc_cancel_on.*no \`oc_match\` chain root/s`; line 299 macro call site inside the `Code.eval_string` heredoc → `oc_cancel_on {:line, ~r/^You stop\\.$/}`.

## Deviations from Plan

### Auto-fixed Issues

**1. [Rule 3 — Blocking] Missed UAT plugin call site at `lib/eclipse/plugins/uat/chain_controls.ex:99`**
- **Found during:** Task 1 verification (`mix compile --warnings-as-errors` failed with `undefined function cancel_on/1 (there is no such import) │ 99 │ cancel_on({:line, @chan_interrupt})` after the `lib/eclipse/plugin.ex` rename).
- **Cause:** The plan's `<interfaces>` section enumerated test-file call sites but did not include the UAT plugin under `lib/eclipse/plugins/uat/`. The UAT plugin is `.gitignore`d (matches `.gitignore` line 16: `/lib/eclipse/plugins/uat/`) and so doesn't appear in tracked-file searches — but it IS compiled by `mix compile`, and the orchestrator's `<task>` reminder explicitly required full-suite green.
- **Fix:** Single mechanical edit, `cancel_on({:line, @chan_interrupt})` → `oc_cancel_on({:line, @chan_interrupt})`. Identical shape to every other migrated call site.
- **Files modified:** `lib/eclipse/plugins/uat/chain_controls.ex` (not staged — file is `.gitignore`d, so it doesn't appear in the commit. The edit exists on disk and is what allowed `mix compile` / `mix test` to pass.)
- **Commit:** N/A (untracked file; the patched version lives in the working tree only).
- **No scope expansion** — this was a pure mechanical extension of the same rename; no architectural decision required (Rule 4 not applicable).

## Internals Preservation (Sanity Check)

Per the plan's DO-NOT-TOUCH list and the orchestrator's reminder #5, these internal references were verified to be **preserved** after the rename:

| Reference                                                   | Where                                                            | Hits |
| ----------------------------------------------------------- | ---------------------------------------------------------------- | ---- |
| `:eclipse_cancel_on` (accumulator atom)                     | `lib/eclipse/plugin.ex`                                          | 5    |
| `cancel_on_entry!/1` (internal helper)                      | `lib/eclipse/plugin.ex` (1 use + 2 defs)                         | 3    |
| `chain.cancel_on` (struct-field read)                       | `lib/eclipse/plugin.ex` (1), `pattern_macro_test.exs` (7), `chain_struct_test.exs` (2) | 10  |
| `:cancel_on` (cancellation reason atom, `{:chain_cancelled, _, :cancel_on}`) | `chain.ex`, `plugin.ex`, `chain_runner.ex`, `chain_controls.ex`, `trigger_dispatcher.ex` | 16   |
| `group_cancel_on_by_def!/2`, `attach_cancel_on_to_chains/2`, `substitute_cancel_on_patterns!/3` | `lib/eclipse/plugin.ex` | unchanged |

No back-compat `defmacro cancel_on` shim — per project memory `project_no_backcompat_milestone_1`, calling bare `cancel_on/1` inside a plugin module after this rename yields the standard Elixir `undefined function cancel_on/1 (there is no such import)` error at compile time, which is the desired behavior.

## Final Verification

```
$ mix compile --warnings-as-errors
(clean — no warnings, no errors)

$ mix test
Finished in 10.2 seconds (1.2s async, 9.0s sync)
2 properties, 470 tests, 0 failures (3 excluded)
```

Leftover-grep sweep:

```
$ grep -rnE "(^|[^_a-z])cancel_on[[:space:]]*[({]" lib/ test/ | grep -vE ":[[:space:]]*#"
test/eclipse/plugin_test.exs:291:    test "IN-01 — orphan cancel_on (no oc_match chain on the same def) raises CompileError" do
test/support/test_plugins.ex:524:  * Two `cancel_on {:line, ...}` declarations compose as OR (SPEC Req. 1).
```

Both remaining matches are inside string literals (test name / `@doc` narrative) — not macro call sites. Plan explicitly directs SKIPPING both (plan lines 227, 267). Zero macro call sites remain.

## Test Count Delta

**0 net new tests.** Pure rename — every previously-existing test was migrated to the new macro name and still asserts the same behavior; no new test was added and none removed. The 470-test full-suite count is identical to the pre-rename baseline.

## Commits

| Hash    | Type     | Subject                                                       |
| ------- | -------- | ------------------------------------------------------------- |
| 54d16b6 | refactor | rename cancel_on DSL macro to oc_cancel_on                    |

One atomic commit on `gsd/phase-06.1-long-running-chain-controls`. Hooks ran (no `--no-verify`); commit signed with the project's configured project SSH key.

## Self-Check: PASSED

- `lib/eclipse/plugin.ex` modified: FOUND (16 edits, verified via grep for `defmacro oc_cancel_on` × 3 + `oc_cancel_on: 1|2|3` × 3 + 2 phrase attributes starting with `"oc_cancel_on "`)
- `test/support/test_plugins.ex` modified: FOUND (2 call sites)
- `test/eclipse/pattern_macro_test.exs` modified: FOUND (8 call sites + 3 regex assertions)
- `test/eclipse/plugin_test.exs` modified: FOUND (1 call site + 1 regex)
- Commit `54d16b6` exists: FOUND (`git log --oneline -1` → `54d16b6 refactor(quick-260515-kx1): rename cancel_on DSL macro to oc_cancel_on`)
- `mix compile --warnings-as-errors`: PASSED
- `mix test`: 470 tests, 0 failures (3 excluded), 2 properties — PASSED
