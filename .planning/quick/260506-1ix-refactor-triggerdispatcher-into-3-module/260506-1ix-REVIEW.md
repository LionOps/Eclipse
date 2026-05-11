---
phase: quick-260506-1ix
reviewed: 2026-05-06T00:00:00Z
depth: deep
files_reviewed: 17
files_reviewed_list:
  - lib/eclipse/application.ex
  - lib/eclipse/chain.ex
  - lib/eclipse/connection_handler.ex
  - lib/eclipse/gmcp_parser.ex
  - lib/eclipse/line_buffer.ex
  - lib/eclipse/match_context.ex
  - lib/eclipse/middleware/trigger_dispatcher.ex
  - lib/eclipse/middleware/trigger_dispatcher/chain_runner.ex
  - lib/eclipse/middleware/trigger_dispatcher/validation.ex
  - lib/eclipse/plugin.ex
  - lib/eclipse/plugins/ping.ex
  - lib/eclipse/plugins/uat_phase_6.ex
  - lib/eclipse/segment.ex
  - lib/eclipse/trigger.ex
  - lib/eclipse/triggers.ex
  - .dialyzer_ignore.exs
  - mix.exs
findings:
  critical: 0
  high: 4
  medium: 5
  low: 6
  info: 3
  total: 18
status: issues_found
---

# PR #19 (Phase 6 + DSL amendment + 3-module refactor) — Code Review

**Reviewed:** 2026-05-06
**Depth:** thorough (deep)
**Branch:** `gsd/phase-06-triggers-aliases-pattern-matching-pr` @ `e7d2cea`
**Diff base:** `origin/main`
**Files reviewed:** 17 source files
**Status:** issues found — 0 critical, 4 high, 5 medium, 6 low, 3 info

## Summary

The Phase-6 substrate, the PR 18 DSL amendment, and the TriggerDispatcher 3-way split landed cohesively. The refactor is by-and-large pure relocation: ETS table attributes stay on `TriggerDispatcher`, table names thread through `ChainRunner` as args, and the GenServer name remains the cross-module rendezvous. `Validation` is a clean defp→def lift with no behavior change.

That said, several pre-existing correctness gaps were carried into the refactor unchanged, plus one substantial doc-vs-code mismatch surfaces only when you read the modules side-by-side. The main concerns:

1. **Hot-path GenServer.call hidden in `ChainRunner.lookup_skeleton/1`** — `:sys.get_state(TriggerDispatcher)` is invoked once per active chain marker AND once per active cursor per inbound segment, contradicting the moduledoc claim "no GenServer hop on the hot path (D-07)". Under load this serializes every cursor advance through one process.
2. **The dispatcher's moduledoc promises `try/rescue` around `:replace` closures, but no such rescue exists** in either `apply_effect/3` or `apply_chain_effect/3`. A user-supplied `:replace` closure that raises crashes the connection process. This regressed silently when the trigger path's bracket was never added.
3. **Cross-process race on `@cursor_index_table`** — both the connection process (in `maybe_start_chain`) and the dispatcher GenServer (in `handle_cast({:cursor_deleted, ...})`) read-modify-write this MapSet-valued table without coordination. With `write_concurrency: true` enabled, one writer's update silently clobbers the other's.
4. **Cursor leak when an OWNER pid (plugin) dies but its conn pid lives on** — the `:DOWN` branch for owner pid never sweeps `@cursor_table`; the defensive `match_delete` on line 566 walks `@all_tables` with a 2-tuple key pattern that does not match the cursor table's 3-tuple keys. The chain skeleton is gone, so subsequent cursor walks find a row but `lookup_skeleton/1` returns nil — the cursor row stays in ETS until the conn pid dies.

The DSL surface (`oc_match` / `oc_then` / `oc_then_maybe`) is well-defended at compile time, but a couple of arities are defined-but-not-imported (dead defmacro clauses) and one clause-ordering surprise lets `[do: literal]` arg shapes match the do-block clause when the user intended a literal.

The bidirectional ConnectionHandler client-direction wiring and the GMCP parser are sound modulo a long-standing telnet correctness issue: subnegotiation passthrough does not escape literal `0xFF` (IAC) bytes inside `payload`, so a payload containing a stray IAC will terminate the subneg envelope early. Real-world risk is low (IRE GMCP JSON traffic doesn't carry 0xFF), but RFC 855 requires the escape.

The Refactor specifically (Tasks 1+2+3 of 260506-1ix) checks out:
- ETS table attributes appear in exactly one module (verified via grep).
- Table names are threaded as args, not duplicated.
- `@conditional_timeout 50` is inlined as the literal `50` in `chain_runner.ex` per the documented deviation; the comment block (lines 11-15, 27-32, 429) clearly flags the divergence.
- Cross-module call sites are minimal: `process/2` → `ChainRunner.advance_cursor`, `apply_trigger/4` (marker clause) → `ChainRunner.maybe_start_chain`, `process/2` → `ChainRunner.reset_cursors_on_prompt`, plus `Validation.*` from the three handle_call clauses.
- The defp→def promotions match the cross-module-call surface; the `@moduledoc false` on both new modules is correct.
- One leftover comment (line 655) says "walks all 6 trigger tables" but the code walks `@all_tables` (8 tables) — see HI-04 below.

No CRITICAL findings. Of the four HIGH findings, three are pre-existing and one (the doc-vs-code `try/rescue` mismatch) was introduced when the chain-effect path was added in 04B and never reconciled with the moduledoc.

---

## High

### HI-01: `apply_chain_effect/3` and `apply_effect/3` do NOT rescue raises from user `:replace` closures — moduledoc claims they do

**File:** `lib/eclipse/middleware/trigger_dispatcher.ex:76-79` (the doc claim) + `lib/eclipse/middleware/trigger_dispatcher.ex:788-806` (trigger path) + `lib/eclipse/middleware/trigger_dispatcher/chain_runner.ex:399-407` (chain path)

**Issue:** The dispatcher's `@moduledoc` says:

> The chain runner's `try/rescue` catches raises but blocking calls (File IO, network IO, GenServer.call) STALL the connection.

There is no `try/rescue` anywhere around the `fun.(captures, seg)` call in `apply_effect/3` (trigger path) or around `fun.(ctx, seg)` in `apply_chain_effect/3` (chain path). A grep for `try\b\|rescue\|catch` in both modules confirms only two `try` blocks exist: the `:ets.delete/1` TOCTOU rescue in `drop_old_then_create/3` and the `:exit, _` catch around the conditional resolver `GenServer.call`. A user-supplied `:replace` closure that raises (e.g. an off-by-one on `captures[:foo]` when the named capture is absent) will propagate up through `Chain.run`, through `process/2`, and crash the `ConnectionHandler` GenServer — taking the connection down. Phase 6 plugin authors writing `oc_match SPEC, :replace do ... end` are explicitly invited to write expression bodies; these CAN raise.

**Fix:** Wrap both call sites symmetrically. Suggested for `chain_runner.ex:399-407`:

```elixir
def apply_chain_effect({:replace, fun}, ctx, seg) when is_function(fun, 2) do
  try do
    case fun.(ctx, seg) do
      new_text when is_binary(new_text) ->
        %{seg | raw_text: new_text, stripped_text: new_text}

      _other ->
        # WR-05: non-binary returns leave segment unchanged.
        seg
    end
  rescue
    e ->
      Logger.warning(
        "Eclipse.Middleware.TriggerDispatcher: :replace closure raised " <>
          "#{Exception.message(e)} — segment unchanged"
      )

      seg
  end
end
```

Same shape in `apply_effect/3`. If the moduledoc behavior is intentional (no rescue), update the doc to match — but the doc claim is the safer contract.

---

### HI-02: `ChainRunner.lookup_skeleton/1` performs a synchronous `:sys.get_state(TriggerDispatcher)` call on every cursor walk — contradicts D-07 "no GenServer hop on the hot path"

**File:** `lib/eclipse/middleware/trigger_dispatcher/chain_runner.ex:350-353`

**Issue:**

```elixir
def lookup_skeleton(key) do
  state = :sys.get_state(Eclipse.Middleware.TriggerDispatcher)
  Map.get(state.chain_skeletons, key)
end
```

Call sites that hit this every segment:

1. `maybe_start_chain/6` (line 40) — every chain-marker hit in the bucket walk.
2. `process/2` in TriggerDispatcher (line 181) — once per active cursor per segment.
3. `reset_cursors_on_prompt/4` (line 495) — once per active cursor on every prompt boundary.

`:sys.get_state/1` is a synchronous `GenServer.call` to the dispatcher (it bypasses `handle_call` but still serializes through the GenServer's internal mailbox). For `N` active connections each with `M` active cursors, every prompt boundary triggers `N*M` synchronous round-trips into a single dispatcher process. A registration / unregistration / `handle_cast({:cursor_deleted, ...})` blocks the entire fleet's cursor walk. The dispatcher moduledoc lines 12-16 explicitly promise the opposite:

> `process/2` is a pure function called from the chain runner with no GenServer hop on the hot path (D-07).

**Fix:** Mirror the trigger-row registry pattern — store chain skeletons in a public ETS table (`:eclipse_chain_skeletons` or fold them into a side-table) keyed by `{owner_pid, chain_id}`. The skeleton write happens inside `handle_call({:register_chain, ...})` (already serialized), the read becomes `:ets.lookup/2`. Threading the skeleton table name through `ChainRunner.*` mirrors the cursor-table threading the refactor already established. This was likely deferred ("ETS write is the source of truth for the cursor walk; GS state is for cleanup paths" comment on line 68 of chain_runner.ex hints the design intended this), but the actual `lookup_skeleton/1` implementation regressed to GS state. Ship the ETS-backed read and the moduledoc claim becomes true.

---

### HI-03: Cross-process race on `@cursor_index_table` — conn process write loses to dispatcher cast write (and vice versa)

**Files:** `lib/eclipse/middleware/trigger_dispatcher/chain_runner.ex:79-84` (conn-process writer), `lib/eclipse/middleware/trigger_dispatcher.ex:521-545` (dispatcher cast writer)

**Issue:** Both writers do read-modify-write on `:eclipse_chain_cursor_index` rows of shape `{conn_pid, MapSet}`:

Conn process (in `maybe_start_chain`, line 79):
```elixir
new_set =
  case :ets.lookup(cursor_index_table, conn_pid) do
    [{^conn_pid, set}] -> MapSet.put(set, {marker.owner, marker.chain_id})
    [] -> MapSet.new([{marker.owner, marker.chain_id}])
  end

:ets.insert(cursor_index_table, {conn_pid, new_set})
```

Dispatcher GenServer (in `handle_cast({:cursor_deleted, {conn_pid, owner, chain_id}}, ...)`, line 522-530):
```elixir
new_set =
  Map.get(state.conns_index, conn_pid, MapSet.new())
  |> MapSet.delete({owner, chain_id})

if MapSet.size(new_set) == 0 do
  :ets.delete(@cursor_index_table, conn_pid)
else
  :ets.insert(@cursor_index_table, {conn_pid, new_set})
end
```

The dispatcher's compute path uses `state.conns_index` (a GS-state mirror), but it WRITES the result to the public ETS table. The conn process reads the same ETS table directly. With `write_concurrency: true` and no synchronization between them:

* Scenario A: conn reads index → dispatcher cast lands → dispatcher computes new set (without conn's pending insertion) → both write back. Conn's write wins, with the deleted entry RESTORED.
* Scenario B: dispatcher cast lands → dispatcher writes (deleted) → conn's read happened-before, conn writes back stale set including the deletion. Same outcome.

Result: `@cursor_index_table` ends up with a stale `{owner, chain_id}` entry pointing to a now-deleted cursor row. Subsequent `process/2` calls on the same conn pid walk that key, `:ets.lookup(@cursor_table, ...)` returns `[]`, the cursor walk returns `acc_seg` and moves on. The orphan index entry persists until either (a) another cursor for the same conn pid completes (re-writing the set without that key — assuming that path actually computes the right set), (b) `:DOWN` clears the entire index for that conn. So the row is a permanent leak for the lifetime of the connection.

Worse: `cursor_count` (the observability counter, line 542) ALSO drifts because the floor-at-0 logic was added precisely to mask this race. The doc on lines 539-541 notes:

> floor at 0 so a stale cast (race with :DOWN cleanup that already match_deleted the cursor row) cannot drive the counter negative.

That `max(.., 0)` is the visible symptom, not a fix.

**Fix (canonical):** Write `@cursor_index_table` exclusively from the dispatcher GenServer. The conn process casts both the start AND the index update, leaving the index ETS table with a single writer. The cost is that subsequent cursor walks see the index update one cast-latency later. Given the cursor walk is bounded per the M-3 design and a single-segment race window already exists between bucket-walk and cursor-walk, this is acceptable.

**Fix (minimal):** Use ETS `:ordered_set` instead of MapSet-valued rows — store one row per `{conn_pid, owner, chain_id}` with no value, and use `:ets.match/2` to enumerate. This avoids read-modify-write entirely. The current per-conn membership lookup becomes `:ets.match(@cursor_index_table, {{conn_pid, :_, :_}})`.

Either fix removes the race; do not ship both.

---

### HI-04: `:DOWN` handler for OWNER pid does not sweep `@cursor_table` — chain skeletons removed but cursor rows leak forever

**File:** `lib/eclipse/middleware/trigger_dispatcher.ex:553-601`

**Issue:** When an owner (plugin) pid dies, the first branch of the `:DOWN` handler runs:

```elixir
Map.get(state.monitors, pid) == ref ->
  owned = Map.get(state.owners_index, pid, MapSet.new())

  Enum.each(owned, fn {direction, source, id} ->
    {:ok, table} = table_for_direction_source(direction, source)
    :ets.delete(table, {pid, id})
  end)

  # Defensive fallback: if the index drifted (shouldn't, but cheap
  # insurance), match-delete by pid in every table.
  Enum.each(@all_tables, fn t -> :ets.match_delete(t, {{pid, :_}, :_}) end)

  # Also drop chain skeletons owned by this pid.
  new_skeletons = ...
```

Two issues:

1. The defensive `match_delete` on line 566 walks `@all_tables`, which includes `@cursor_table` and `@cursor_index_table`. The pattern `{{pid, :_}, :_}` is a 2-element row — the cursor table has 3-element rows `{{conn_pid, owner, chain_id}, step_index, ctx}`, the index table has 2-element rows but keyed by `conn_pid` (a single pid, not a tuple). The match_delete matches NEITHER. Wasted ETS round-trips, no cleanup.

2. There is no targeted cleanup of cursors keyed by the dying owner. If the owner is a plugin that registered a multi-step chain, `(*conn_pid*, owner, chain_id)` cursor rows on every connection that ever opened a cursor for this chain remain in `@cursor_table`. Subsequent `process/2` runs on those connections find the cursor row, call `lookup_skeleton({owner, chain_id})` → nil (skeleton was dropped on line 569-572), the `if chain do` branch in `process/2` returns `acc_seg`, and the cursor stays. Same on prompt boundary: `reset_cursors_on_prompt` calls `lookup_skeleton(...)` → nil, the `if chain && chain.reset_on_prompt` is false, no `:ets.delete` runs. The row leaks for the lifetime of the conn pid.

Same bug shape applies to `Eclipse.Triggers.unregister/2` against a multi-step chain id — the chain marker is removed from its bucket and the skeleton is dropped, but active cursors on every conn pid linger.

**Fix:** Add cursor sweep to the owner-DOWN branch and to `handle_call({:unregister, ...})`:

```elixir
# In the owner-DOWN branch, after dropping skeletons:
chain_ids_for_owner =
  state.chain_skeletons
  |> Enum.filter(fn {{owner, _id}, _chain} -> owner == pid end)
  |> Enum.map(fn {{_owner, id}, _chain} -> id end)

Enum.each(chain_ids_for_owner, fn chain_id ->
  # Match-delete cursor rows where the middle key element is `pid` and
  # the third is `chain_id`. ETS supports this via match_delete with
  # explicit positional placeholders.
  :ets.match_delete(@cursor_table, {{:_, pid, chain_id}, :_, :_})
end)

# conns_index also needs walking — for every conn_pid in conns_index,
# remove {pid, chain_id} entries from its MapSet. This is O(N_conns) but
# only on the rare owner-death path.
new_conns_index =
  Enum.reduce(state.conns_index, %{}, fn {conn_pid, set}, acc ->
    purged = MapSet.reject(set, fn {o, _id} -> o == pid end)
    if MapSet.size(purged) == 0,
      do: :ets.delete(@cursor_index_table, conn_pid),
      else: :ets.insert(@cursor_index_table, {conn_pid, purged})
    if MapSet.size(purged) == 0, do: acc, else: Map.put(acc, conn_pid, purged)
  end)
```

Drop the line 566 defensive sweep entirely (it does nothing useful for cursor tables and the targeted line 559-562 sweep covers trigger tables exhaustively via `owners_index`).

The `unregister` path needs the same sweep (in `handle_call({:unregister, id, owner}, ...)` after `find_and_delete` succeeds) to prevent imperative-unregister-while-cursor-active leaks.

---

## Medium

### ME-01: Cross-bucket `update/2` uses `:ets.insert/2` not `:ets.insert_new/2` — silently overwrites existing trigger in target bucket

**File:** `lib/eclipse/middleware/trigger_dispatcher.ex:454-455`

**Issue:**

```elixir
{:ok, new_table} = table_for_direction_source(updated.direction, updated.source)
:ets.insert(new_table, {{owner, id}, updated})
```

The cross-bucket migration arm of `handle_call({:update, ...})` blindly inserts into the destination bucket. `register/1` and `register_chain/1` use `:ets.insert_new/2` and return `{:error, :duplicate}` on collision, but `update/2` bypasses that check. If a separate trigger with the same `{owner, id}` already exists in the destination bucket (e.g. concurrent `register` for the new direction/source), it is silently overwritten. The Triggers `@spec` for `update/2` doesn't include `{:error, :duplicate}` in its return type, so the caller never sees the collision.

**Fix:** Use `:ets.insert_new/2` and return `{:error, :duplicate}` on false. Update the spec to include the new error tag.

---

### ME-02: `find_existing/2` and `find_and_delete/2` walk `@all_tables` (8 tables) but the comment says "all 6 trigger tables"

**File:** `lib/eclipse/middleware/trigger_dispatcher.ex:655-684`

**Issue:** Comment on line 655 says "find_existing and find_and_delete walk all 6 trigger tables." Both functions actually iterate `@all_tables` which is `@trigger_tables ++ [@cursor_table, @cursor_index_table]` (8 tables). The cursor tables have different key shapes (`{conn_pid, owner, chain_id}` 3-tuples vs `conn_pid` single pids), so the `:ets.lookup(table, {owner, id})` and `:ets.take(table, {owner, id})` calls never match — they're wasted ETS round-trips on the registration / unregistration path.

This is a code-quality issue (correctness preserved by accident — the `2-tuple {owner, id}` key just doesn't exist in the cursor tables). It became visible during the refactor only because both functions and the constant were now grep-adjacent.

**Fix:** Iterate `@trigger_tables` instead of `@all_tables` (or rename `@trigger_tables` → `@bucket_tables` and use that). Update the comment if the alias changes.

---

### ME-03: Conditional chain resolvers receive only the FIRST frame's captures (loses all but the root step's data)

**File:** `lib/eclipse/middleware/trigger_dispatcher/chain_runner.ex:462-481`

**Issue:** `unwrap_conditional_captures/1` extracts `caps` from the head of the `frames` list:

```elixir
def unwrap_conditional_captures(%Eclipse.MatchContext{frames: [%{captures: caps} | _]}) do
  ...
end
```

For a multi-step chain whose terminator declares `:conditional`, the resolver receives only the captures from the FIRST frame (`oc_match` root) — the rest of the matched steps are silently dropped. The handler arity-3 contract (`captures, seg, state`) was inherited from 5.2 single-trigger conditionals, which had only one match. A plugin author writing a multi-step `oc_match → oc_then → oc_then` chain with `:conditional` on the terminator and expecting to see all three steps' data will get only the root step.

The doc on lines 462-466 acknowledges this is intentional ("conditional handler is arity-3 (not arity-4 — conn_pid is NOT threaded)"), but conn_pid threading is a different concern from frame visibility. The comment doesn't justify why all-but-first frames vanish.

**Fix:** Either (a) pass the full `%MatchContext{}` as the captures arg for chain conditionals (uniform with non-conditional chains, even though it changes the 5.2 single-trigger conditional shape — the no-backcompat-through-milestone-1 rule covers this), or (b) document the limitation prominently in `Eclipse.Plugin.@moduledoc` so plugin authors know to declare conditional only on length-1 chains, and add a compile-time validation in `validate_chain!/2` that rejects `:conditional` on multi-step chains.

Recommend (a): pass the MatchContext, drop the unwrap.

---

### ME-04: Subnegotiation passthrough does not escape literal `0xFF` (IAC) bytes — RFC 855 violation, premature subneg termination

**Files:** `lib/eclipse/connection_handler.ex:570` (server-direction passthrough) + `lib/eclipse/connection_handler.ex:660` (client-direction passthrough) + `lib/eclipse/segment.ex:171-173` (GMCP encode)

**Issue:** Three call sites emit `<<0xFF, 0xFA, opt>> <> payload <> <<0xFF, 0xF0>>` without escaping `0xFF` bytes inside `payload`. RFC 855 §3 requires:

> Within a subnegotiation, an IAC byte must be doubled if it appears in the data.

A payload containing `<<255>>` will be parsed by the receiver as an IAC SE (`0xFF 0xF0`) early — the rest of the payload becomes plain text and corrupts the receiver's parser state. In production GMCP traffic this is a non-issue (JSON encodes high-byte characters as `\uXXXX` escapes), but:

* Hostile / malformed server payloads CAN contain literal 0xFF.
* Future TTYPE responses, NAWS values, MSDP / MSP subnegs may contain raw bytes.
* The TTYPE round-trip path (line 660) re-emits the parser's decoded `payload` — if the parser already unescaped IAC bytes, re-encoding without re-escaping is incorrect by inversion symmetry.

**Fix:** Add an escape helper:

```elixir
defp escape_iac(payload) when is_binary(payload) do
  :binary.replace(payload, <<0xFF>>, <<0xFF, 0xFF>>, [:global])
end
```

Apply to all three sites. Verify the parser's subneg payload-extraction inverts the same way (un-double IAC IAC inside subneg payloads).

Severity is MEDIUM rather than HIGH because real-world MUDs and JSON-encoded GMCP do not exercise this path; it is a correctness hazard that surfaces only with adversarial or non-IRE traffic.

---

### ME-05: `cursor_count` observability counter masks correctness bugs with `max(... - 1, 0)` floor

**File:** `lib/eclipse/middleware/trigger_dispatcher.ex:542, 594`

**Issue:** Two sites floor `cursor_count` at zero:

```elixir
new_cursor_count = max(state.cursor_count - 1, 0)
```

The doc on lines 539-541 says this is to handle a race between `:DOWN` cleanup and `cursor_deleted` casts. But if races against other paths (HI-03, HI-04) eventually drive the counter ABOVE the actual cursor count, the floor doesn't catch over-counts. The counter is purely advisory (no behavior depends on it) but its current implementation hides the symptoms of the underlying races rather than surfacing them.

**Fix (preferred):** Compute `cursor_count` lazily on demand from `:ets.info(@cursor_table, :size)` — single ETS read, always exact. Drop the `cursor_count` GS-state field and the increment/decrement bookkeeping entirely. The `count_cursors/0` helper becomes:

```elixir
def count_cursors, do: :ets.info(@cursor_table, :size)
```

This eliminates an entire class of drift bugs and is faster than the current GenServer.call.

---

## Low

### LO-01: `tables: @all_tables` field in dispatcher's GS state is set in `init/1` and never read

**File:** `lib/eclipse/middleware/trigger_dispatcher.ex:293`

State is built with `tables: @all_tables` but no code reads `state.tables`. Dead field — likely vestigial from an earlier iteration where the table list was meant to be runtime-configurable.

**Fix:** Remove the field.

---

### LO-02: `oc_match` arity-5 defmacro clauses (lines 319-326, 328-333) are not in the `import` list — dead defmacros under normal usage

**File:** `lib/eclipse/plugin.ex:319-333` + `lib/eclipse/plugin.ex:549-560`

The `import Eclipse.Plugin` block in `__using__/1` only imports `oc_match: 1, 2, 3, 4`. The two defined arity-5 clauses (designed to catch `oc_match SPEC, _flag, :replace, _value, [{:do, _block}]` shapes) cannot be reached via the imported alias. They CAN be reached via fully-qualified `Eclipse.Plugin.oc_match(...)` calls, but no documented surface uses that form.

**Fix:** Either drop the arity-5 clauses (they encode the same constraint as the validate_chain! "no double-replace" check that runs anyway), or add `oc_match: 5` to the import list to actually catch the form at the macro layer.

---

### LO-03: `apply_trigger/4` clause set is non-exhaustive — a malformed bucket row crashes the conn process with FunctionClauseError

**File:** `lib/eclipse/middleware/trigger_dispatcher.ex:238-259`

Two clauses: `%{__chain__: true} = marker` and `%Eclipse.Trigger{} = t`. A row whose value is neither shape (impossible via the writers, but possible via an adversarial future contributor) raises FunctionClauseError, killing the conn process. Defensive fallback would be safer.

**Fix:** Add a third clause that logs the malformed row and returns `acc` unchanged.

---

### LO-04: `delete_cursor/2` requires its key arg to be a 3-tuple — malformed key crashes the conn process

**File:** `lib/eclipse/middleware/trigger_dispatcher/chain_runner.ex:375-378`

```elixir
def delete_cursor({_conn_pid, _owner, _chain_id} = key, cursor_table) do
  :ets.delete(cursor_table, key)
  GenServer.cast(Eclipse.Middleware.TriggerDispatcher, {:cursor_deleted, key})
end
```

No fallback clause. Same defensiveness issue as LO-03.

**Fix:** Either keep the strict guard and add a fallback clause that logs+drops, or relax the guard to `(key, cursor_table) when is_tuple(key)`.

---

### LO-05: `oc_then` clause ordering — `oc_then SPEC, :replace, [do: literal]` matches the literal-value error message

**File:** `lib/eclipse/plugin.ex:414-419` + `lib/eclipse/plugin.ex:421-428`

`oc_then(spec, :replace, [do: block])` matches the line 414 clause (`oc_then(_spec, :replace, _value)`) — `_value` matches the keyword list. The error message is "is only valid on length-1 chains; `oc_then` cannot declare :replace." which is correct in spirit but says "literal value" implicitly. The user wrote `do BODY end`. Matters only for error-message clarity.

**Fix:** Either explicitly match `[{:do, _block}]` ahead of the `_value` clause to give a more precise error, or rephrase the existing message to cover both forms.

---

### LO-06: `String.to_atom/1` on regex named-capture keys (`atomize_keys/1`)

**File:** `lib/eclipse/middleware/trigger_dispatcher/chain_runner.ex:567-569`

```elixir
def atomize_keys(string_map) do
  Enum.into(string_map, %{}, fn {k, v} -> {String.to_atom(k), v} end)
end
```

Atom names come from regex `(?<name>...)` capture-group names, which originate from plugin source (compile-time, bounded set). Safe in practice. A plugin that builds regexes from external input (config files, MUD-supplied data) would hit unbounded atom creation and could blow the BEAM atom table. No such code path exists today.

**Fix:** None required. Add a comment noting the safety assumption (regex sources are plugin-author code, not external input). If you want defense-in-depth, switch to `String.to_existing_atom/1` and require the plugin to declare the capture-key atoms via a module attribute — but that's a substantial UX hit for marginal safety benefit.

---

## Info

### IN-01: Refactor preserved every documented hot-path invariant — verified

**Files:** `lib/eclipse/middleware/trigger_dispatcher.ex`, `lib/eclipse/middleware/trigger_dispatcher/chain_runner.ex`, `lib/eclipse/middleware/trigger_dispatcher/validation.ex`

Verified during review:
* ETS table-name attributes appear in exactly one file (`grep` confirms).
* Every Validation function is a clean defp→def lift with the WR-01, WR-03, IN-06 comments preserved.
* Every ChainRunner function is a clean defp→def lift; D-01 / D-03 / D-09 / M-1 / M-3 / WR-04 / WR-05 comments preserved.
* `@conditional_timeout 50` is inlined as the literal `50` in `chain_runner.ex:433` per the documented deviation; the comment block on lines 11-15, 27-32, 429 explicitly flags the divergence and points back to the canonical attribute.
* Cross-module call surface is minimal (5 sites: `process/2` → `ChainRunner.advance_cursor` and `reset_cursors_on_prompt`; `apply_trigger` marker clause → `ChainRunner.maybe_start_chain`; three Validation calls).
* The cursor + cursor-index ETS tables remain singly-owned (created in dispatcher's `handle_continue`).

No "while you're in there" deviations. Pure relocation, as the plan specified.

---

### IN-02: `Eclipse.Chain.step` type spec is incomplete vs runtime shape — already known and ignored in `.dialyzer_ignore.exs`

**File:** `lib/eclipse/chain.ex:52-60` + `.dialyzer_ignore.exs:25-37`

The runtime step map carries `:kind`, `:step_name`, `:context` fields not in the public step type spec. The .dialyzer_ignore.exs entry on lines 25-37 documents this and points to "Phase 6.x cleanup (todos/2026-05-01)". Two new ignores were added for `ping.ex` and `uat_phase_6.ex` which trip the same false positive via the macro-generated `register_chain` call.

**Fix:** Folded into the audit-past-phases-for-back-compat todo. No action needed for this PR.

---

### IN-03: Phase 6 macro DSL has solid compile-time validation surface — defensive against most authoring mistakes

**File:** `lib/eclipse/plugin.ex` (`oc_match` / `oc_then` / `oc_then_maybe` defmacros)

Verified during review:
* Direction-uniform chains enforced (`:client` on `oc_then` / `oc_then_maybe` raises).
* `:gag` / `:replace` only on length-1 (raises on `oc_then` / `oc_then_maybe`; validate_chain! re-checks at __before_compile__ time).
* `:replace` requires either literal value OR do-block, not both.
* `:replace` requires SOME value form (no bare `:replace` flag).
* `@trigger` and `@eclipse_alias` removal both raise CompileError pointing at the new surface.
* Handler arity validation (3 for conditional, 4 otherwise).
* Duplicate chain ids and duplicate step names within a chain caught.
* Cyclic `@pattern` references caught after 8 substitution iterations.

The macro layer is well-defended — most user errors surface as CompileError at the right line. The few escape hatches (LO-02, LO-05) are minor.

---

_Reviewed: 2026-05-06_
_Reviewer: gsd-code-reviewer (deep depth)_
_Branch tip: `e7d2cea`_
_Lines reviewed: ~3,500 insertions across 17 files_
