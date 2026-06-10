---
slug: address-pr-30-reviewer-comments-rename-b
status: complete
---

# Quick Task Summary: Address PR 30 Reviewer Comments

## Completed

All 5 reviewer comments addressed:

1. **Renamed `Eclipse.Plugins.BT.Target` → `Eclipse.Plugins.Core.Target`**
   - File: `lib/eclipse/plugins/core/target.ex`
   - Plugin atom: `:eclipse_core_target`
   - ETS table: `:eclipse_core_target`

2. **Added `BTLoop.register_state_provider/2`**
   - New 2-arity overload in `lib/eclipse/bt/loop.ex`
   - Accepts `:ets_table` and `:initial` keyword opts
   - Creates ETS table in caller's process (correct ownership), inserts initial row, then registers

3. **Updated target `eclipse_init/1` to use new API**
   - Reduced from 3 lines of ETS setup + register to one `register_state_provider/2` call

4. **Fixed comment placement in `loop.ex`**
   - Moved GMCP trigger comment to sit above both `Events.subscribe(:eclipse_plugin_reloaded)` and `register_gmcp_triggers()`

5. **Fixed `wait_for_down/1` in `loop_test.exs`**
   - Was returning `:ok` immediately; `:sys.get_state` doesn't guarantee `:DOWN` was processed if registrant hasn't exited
   - Now takes a `pid` arg, monitors it, and receives the `:DOWN` message before returning
   - This was the root cause of the flaky test (1 failure in full suite)

## Test Results

- 807 tests, 0 failures (was 1 failure before fixing `wait_for_down`)
- `mix compile --warnings-as-errors` clean

## PR Branch

Re-synced `gsd/phase-09-combat-intelligence-pr` via filter-branch to include all phase commits (CR-01..CR-04, WR-01..WR-05, IN-01..IN-03, reviewer comment fixes). 57 commits, 0 transient planning files.
