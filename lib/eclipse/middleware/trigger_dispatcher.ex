defmodule Eclipse.Middleware.TriggerDispatcher do
  @moduledoc """
  Built-in middleware (Phase 05.2 — Req. 7; Phase 6 — D-04 bidirectional).
  `process/2` walks the matching direction-tagged source-bucketed ETS table
  once per inbound segment, applies effects per D-24, and fires notifications
  per D-25.

  ## Architecture

  This module is BOTH a `use Eclipse.Middleware`-injected `process/2` stage
  AND a named GenServer that owns the trigger registry. The two halves live
  in the same module because they share the source-bucketed ETS tables —
  the GenServer creates the tables (on `handle_continue/2` for heir-ordering
  per Pitfall 3) and serializes register/unregister/update/register_chain
  writes; `process/2` is a pure function called from the chain runner with
  no GenServer hop on the hot path (D-07).

  Cursor state machine and chain-effect application live in
  `Eclipse.Middleware.TriggerDispatcher.ChainRunner`; pure
  registration-time validation predicates live in
  `Eclipse.Middleware.TriggerDispatcher.Validation`. Both are
  `@moduledoc false` internal modules — public surface stays here.

  ## ETS layout (Phase 6 Plan 04A — D-04 bidirectional + 6 direction-tagged buckets)

  Six named tables — `:eclipse_triggers_server_line`,
  `:eclipse_triggers_server_prompt`, `:eclipse_triggers_server_gmcp`,
  `:eclipse_triggers_client_line`, `:eclipse_triggers_client_prompt`,
  `:eclipse_triggers_client_gmcp` — each `[:named_table, :public, :set,
  {:read_concurrency, true}, {:heir, pluginmanager_pid, nil}]`. Rows keyed
  by `{owner_pid, id}`. `Eclipse.Triggers.all_for_source/2` returns the
  contents of one bucket without filtering.

  Plan 04A's bucket layout REPLACES the 5.2 three-table layout outright per
  the Project Assumption (no backwards compatibility required through
  milestone 1). Existing 5.2 callers default to `direction: :server` via the
  `Eclipse.Trigger.direction` field default landed in Plan 02. The
  `owners_index` key shape moves from `{source, id}` to
  `{direction, source, id}` mechanically — no shim, no dual-shape walk.

  Cursor + cursor-index ETS tables are deferred to Plan 04B (runtime cursor
  advance lands there). Plan 04A's scope is pure registration.

  ## Heir + restart strategy (Pitfall 3)

  On normal start: tables are created in `handle_continue(:create_tables, state)`
  AFTER `init/1` returns, so `Eclipse.PluginManager` (the heir) is reachable
  via `Process.whereis/1`. On TriggerDispatcher restart: tables are
  heir-transferred to PluginManager which `:ets.delete`s them; then this
  module's `handle_continue/2` recreates them empty. Plugins re-emit their
  declarative `@trigger`s on plugin-init (Req. 8). Imperative triggers are
  LOST (gemini Concern, LOW — documented in `Eclipse.Triggers.@moduledoc`).

  ## Conditional resolver timeout (D-21, D-22)

  `GenServer.call(plugin_pid, {:resolve_conditional, ...}, 50)` — on
  `:exit, {:timeout, _}` the dispatcher logs `:warning` and falls back to
  `:none`. This isolates the connection process from a hung plugin; the
  plugin remains alive (the timeout is a CALLER-side cancellation, not a
  termination).

  ## Conditional resolver notification contract

  `:conditional` triggers do NOT emit `{:trigger_match, id, ctx, seg, conn_pid}`
  notifications regardless of what the resolver returns (`:none`, `:gag`, or
  `{:replace, fun}`). The resolver itself IS the notification mechanism — it
  receives the segment directly via the `{:resolve_conditional, id, ctx, seg}`
  call (where `ctx` is a `%Eclipse.MatchContext{}`). Adding an async
  `:trigger_match` cast on top would be double-dispatch.
  Plugin authors who need to observe the resolved effect should read it from
  the `{effect, new_state}` return value of their `handle_call/3` resolver.

  ## Hot-path warning for `{:replace, fn}`

  `apply_effect/3` for `{:replace, fun}` calls `fun.(captures, seg)`
  synchronously inside the chain runner — i.e. inside the
  `Eclipse.ConnectionHandler` process. The chain runner's `try/rescue/catch`
  isolates raises, throws, AND exits from user closures (HI-01 + WR-01),
  but blocking calls (File IO, network IO, GenServer.call) STILL STALL the
  connection — Elixir can't catch `Process.sleep`. Per
  `Eclipse.Triggers.@moduledoc` (REVIEW REVISION): `:replace` closures
  MUST NOT block.

  ## Chain markers (Plan 04B unified shape)

  `register_chain/1` writes a chain-marker map for ALL chains (length-1
  AND length-N) per Plan 04B's unified registration shape:
  `%{__chain__: true, chain_id: ..., step_count: ..., owner: ...,
     source: ..., direction: ..., pattern: ..., effect: ..., notify: ...}`.

  See `insert_chain_row/3`. Length-1 chains complete inline in the bucket
  walk via `apply_trigger/4`'s `__chain__: true` clause (D-03 fast path,
  no cursor write). Length-N chains write a cursor row on first match
  and advance through the cursor walk. Plan 04B's `process/2` cursor-advance branch is what
  activates them. The marker is committed to the bucket purely so 04B's
  diff is a behavior addition, not a registration change.
  """

  use Eclipse.Middleware,
    name: :trigger_dispatcher,
    direction: [:server, :client],
    priority: 100

  require Logger

  alias Eclipse.MatchContext
  alias Eclipse.MatchContext.Frame
  alias Eclipse.Middleware.TriggerDispatcher.ChainRunner
  alias Eclipse.Middleware.TriggerDispatcher.Validation

  # Phase 6 Plan 04A — six direction-tagged source-bucketed ETS tables (D-04)
  @server_line_table :eclipse_triggers_server_line
  @server_prompt_table :eclipse_triggers_server_prompt
  @server_gmcp_table :eclipse_triggers_server_gmcp
  @client_line_table :eclipse_triggers_client_line
  @client_prompt_table :eclipse_triggers_client_prompt
  @client_gmcp_table :eclipse_triggers_client_gmcp

  # Phase 6 Plan 04B — cursor + cursor-index tables (D-01 hot path; M-3 indexed walk)
  @cursor_table :eclipse_chain_cursors
  @cursor_index_table :eclipse_chain_cursor_index

  # IN-03 — the cursor row is a 6-tuple `{key, step_index, ctx,
  # deadline_slot, idle_slot, notify_pid}` (Phase 6.1 SPEC Req. 8 /
  # D-03; BL-02 fix per Decision G-01). All three bulk-sweep sites
  # (unregister / owner-:DOWN / conn-:DOWN) pass the same trailing
  # `:_, :_, :_, :_, :_` wildcard for slots 2..6 — only the 3-element
  # cursor key differs. See `cursor_wildcard_match_spec/1` for the
  # single source of truth.

  # HI-02 — chain skeletons live in ETS, not GS state, so the per-segment
  # cursor-walk lookup (`ChainRunner.lookup_skeleton/1`) does NOT take a
  # GenServer hop on the hot path (D-07). Writers (register/unregister/
  # owner-DOWN) all run inside the dispatcher's serialized handle_call
  # / handle_info so the ETS table has a single writer.
  @chain_skeletons_table :eclipse_chain_skeletons

  @trigger_tables [
    @server_line_table,
    @server_prompt_table,
    @server_gmcp_table,
    @client_line_table,
    @client_prompt_table,
    @client_gmcp_table
  ]
  # ME-02 + LO-01 — `@all_tables` was retired after the trigger lookup paths
  # narrowed to `@trigger_tables` only. Cursor / cursor-index / skeletons
  # tables have their own ETS module attributes used at their specific call
  # sites; no aggregate is needed.

  # D-21
  @conditional_timeout 50

  # Override the default-nil from `use Eclipse.Middleware` — TriggerDispatcher
  # owns ETS, so __eclipse_table__/0 returns the canonical "primary" bucket
  # name. PluginManager.middleware_chain/1 in Plan 06 uses this for chain
  # composition; the dispatcher's process/2 ignores its `table` argument
  # and reads all six buckets via `Eclipse.Triggers.all_for_source/2`.
  # NOTE: __eclipse_table__/0 is NOT a behaviour callback — it's an injected
  # accessor with a `defoverridable` default. Do not add @impl annotations.
  def __eclipse_table__, do: @server_line_table

  # ---------------------------------------------------------------------------
  # Eclipse.Middleware behaviour — pure-function in-path stage (D-07)
  # ---------------------------------------------------------------------------

  @impl Eclipse.Middleware
  def process(%Eclipse.Segment{source: dir, type: src} = seg, _table) do
    # Plan 04B (D-09): conn_pid is captured once and threaded through the reduce
    # closure + cursor walk. Chain runner runs in the ConnectionHandler process,
    # so `conn_pid = self()` at the dispatcher's call site.
    conn_pid = self()
    rows = Eclipse.Triggers.all_rows_for_source(dir, src)

    # Pass 1: bucket walk. Both %Eclipse.Trigger{} rows AND chain-marker maps
    # live in the same bucket — apply_trigger/4 head-pattern-matches to route.
    # Each row is matched against the ORIGINAL segment so a `:replace` earlier
    # in the list can't mask matches for later triggers (Pitfall: naive
    # `acc`-threaded matching makes the order of `:gag` vs `:replace`
    # observable, which contradicts D-24's "any :gag wins" semantics).
    # Effects are still ACCUMULATED into `acc` so flags from earlier triggers
    # persist. Length-N chain markers write a NEW cursor row in this pass via
    # maybe_start_chain/4 — `acc` flows through unchanged. Length-1 chain
    # markers complete inline and may mutate `acc` (gag, replace).
    seg_after_bucket =
      Enum.reduce(rows, seg, fn t, acc ->
        apply_trigger(t, acc, seg, conn_pid)
      end)

    # Pass 2: cursor walk. Per RESEARCH WARNING dim 5 / M-3, the walk is bounded
    # to O(active_chains_for_this_connection) by the cursor-index lookup.
    # HI-03 — cursor-index is keyed by {conn_pid, owner, chain_id}; match
    # against the conn_pid prefix to enumerate {owner, chain_id} pairs.
    cursor_keys =
      :ets.match(@cursor_index_table, {{conn_pid, :"$1", :"$2"}})
      |> Enum.map(fn [owner, chain_id] -> {owner, chain_id} end)

    seg_after_cursors =
      Enum.reduce(cursor_keys, seg_after_bucket, fn {owner, chain_id}, acc_seg ->
        # Phase 6.1 SPEC Req. 8 / D-03 — 6-tuple cursor row (Gap Closure
        # 2026-05-11 / BL-02 fix per Decision G-01); trailing
        # `_deadline_slot, idle_slot, _notify_pid` are slots 4/5/6. Slots
        # 4/5 are `{correlation_ref, send_after_ref} | nil` (Plan 05 timer
        # refs). D-04 — bind idle_slot + thread it along with
        # chain.idle_timeout into advance_cursor/10. Slot 6 (`_notify_pid`)
        # is the cursor-insert-time cache of `chain.notify` — consumed by
        # the dispatcher's :cursor_timeout `handle_info` clause for
        # race-free notification on timer fire. This synchronous cursor-
        # walk path still uses the skeleton-derived `chain.notify` via
        # `notify_chain_cancelled/2` because the conn-process ordering
        # does not suffer the BL-02 race.
        case :ets.lookup(@cursor_table, {conn_pid, owner, chain_id}) do
          [{_key, step_index, ctx, _deadline_slot, idle_slot, _notify_pid}] ->
            chain = ChainRunner.lookup_skeleton({owner, chain_id}, @chain_skeletons_table)

            cond do
              # Phase 6.1 review amendment 2 / OpenCode LOW — skeleton has
              # been dropped (typical: owner died / unregistered) while the
              # cursor row is still alive. Route through the unified delete
              # helper so the cursor row is cleaned up immediately rather
              # than waiting for the next owner :DOWN sweep. delete_cursor/2
              # returns :already_deleted cleanly if a concurrent path beat
              # us (Plan 03 review amendment 1's race-safe discriminator).
              # We discard the return — no notification is sent because
              # there's no chain skeleton to read .notify from. This MUST
              # be the first arm so subsequent arms can safely deref
              # chain.cancel_on.
              is_nil(chain) ->
                _ =
                  ChainRunner.delete_cursor(
                    {conn_pid, owner, chain_id},
                    @cursor_table
                  )

                acc_seg

              # Phase 6.1 WR-01 — chains are direction-uniform (D-05). The
              # cursor index is keyed by `conn_pid` only (HI-03), so this
              # enumeration includes cursors of BOTH directions. Skip any
              # cursor whose chain skeleton's `:direction` does not match
              # the segment's `:source`. Without this guard, a client-
              # direction `:line` segment whose text incidentally matches
              # a server-direction chain's `cancel_on` or current-step
              # pattern would cancel / advance the server-direction
              # cursor — violating the documented direction-uniform
              # contract. The bucket walk above is already direction-
              # filtered via `Eclipse.Triggers.all_rows_for_source/2`;
              # this arm carries the same invariant into the cursor walk.
              chain.direction != seg.source ->
                acc_seg

              # Phase 6.1 SPEC Req. 5 — cancel wins over step advance.
              # cancel_on precedence pass per D-05: delete the cursor (helper
              # cancels both timer slots — inert in Plan 04, load-bearing
              # after Plan 05), emit {:chain_cancelled, id, :cancel_on}, and
              # return acc_seg unchanged so the segment passes through to
              # the prompt sweep AND sibling triggers/chains in the same
              # dispatcher pass (Req. 3 pass-through). The synchronous conn-
              # process ordering between delete_cursor and notify means no
              # race window can interleave a duplicate cancel notification
              # here, so we discard delete_cursor/2's discriminator —
              # Plan 05's :cursor_timeout handle_info is the one consumer
              # of the discriminator.
              ChainRunner.cancel_match?(chain, seg, ctx) ->
                _ =
                  ChainRunner.delete_cursor(
                    {conn_pid, owner, chain_id},
                    @cursor_table
                  )

                ChainRunner.notify_chain_cancelled(chain, :cancel_on)
                acc_seg

              true ->
                # WR-05: thread BOTH the original `seg` (used by match_chain_step
                # for cursor advance decisions — matching against pre-mutation
                # text so a `:replace` from an earlier trigger in the bucket walk
                # doesn't change what subsequent cursors see) AND `acc_seg` (the
                # effect-composed segment that complete_chain applies the chain's
                # final effect to, so a terminator-step `{:replace, fn}` composes
                # correctly with bucket-walk mutations).
                ChainRunner.advance_cursor(
                  {conn_pid, owner, chain_id},
                  step_index,
                  ctx,
                  chain,
                  seg,
                  acc_seg,
                  conn_pid,
                  @cursor_table,
                  idle_slot,
                  chain.idle_timeout
                )
            end

          [] ->
            # SPEC Req. 4 — no cursor row means no cancel_on evaluation
            # happens for this chain on this segment. The cancel_on precedence
            # pass lives INSIDE the cursor walk per design; this `[]` arm
            # short-circuits the entire pass for any chain without an active
            # cursor on this conn_pid.
            acc_seg
        end
      end)

    # Pass 3: prompt-boundary cursor sweep (Req. 5 + Pitfall 6). Runs AFTER
    # the bucket walk + cursor walk so :prompt-rooted chains have already had
    # a chance to fire / advance.
    #
    # Phase 6.x prompt-as-flush — cursors with `reset_on_prompt: true` AND at
    # least one accumulated frame fire the chain handler with whatever frames
    # exist before the cursor is cleared. This makes the prompt boundary the
    # natural terminator for ad-hoc listings (e.g. inventory, ability lists)
    # where the row count is unknown ahead of time. Effect application is
    # suppressed on prompt-flush — the declared chain `effect:` belongs to
    # the terminator step that didn't match. The prompt segment passes
    # through unchanged. `:conditional` chains never flush on prompt — they
    # require the synchronous resolver path that prompt-boundary fire can't
    # provide; they clear-without-fire as before.
    if seg.type == :prompt do
      ChainRunner.reset_cursors_on_prompt(
        conn_pid,
        seg,
        @cursor_table,
        @cursor_index_table,
        @chain_skeletons_table
      )
    end

    seg_after_cursors
  end

  # Plan 04B — chain markers carry runtime semantics. Length-1 chains take
  # the D-03 fast path inside maybe_start_chain (no cursor write — the marker
  # IS the terminator). Length-N chains write a cursor + monitor the conn pid.
  # The bucket-pass `acc` is updated to the chain-effect-applied segment for
  # length-1 completions so :gag / :replace effects compose correctly with
  # other triggers in the same bucket walk.
  defp apply_trigger(%{__chain__: true} = marker, acc, seg, conn_pid) do
    # Phase 6.2 SPEC Req 3 — gate on the enabled bit carried in the bucket-walk
    # row. Short-circuits BOTH the cursor write (length-N) AND the inline
    # completion (length-1) since both run inside maybe_start_chain/7.
    # Reads off the already-fetched marker map — no extra ETS lookup (hot-path
    # cost budget constraint). Pitfall 8 — single gate covers both length-1 and
    # length-N paths because maybe_start_chain handles both.
    # WR-01 fix: defensive Map.get/3 with `true` default — production markers
    # from insert_chain_row/3 always set :enabled, but test scaffolds or future
    # imperative ETS inserts producing a marker without :enabled would crash
    # the conn process with KeyError on bare dot-access. Mirrors the defensive
    # Map.get pattern used elsewhere for marker fields (chain_id/id).
    if Map.get(marker, :enabled, true) do
      ChainRunner.maybe_start_chain(
        marker,
        acc,
        seg,
        conn_pid,
        @cursor_table,
        @cursor_index_table,
        @chain_skeletons_table
      )
    else
      acc
    end
  end

  defp apply_trigger(%Eclipse.Trigger{} = t, acc, seg, conn_pid) do
    # Phase 6.2 SPEC Req 3 — gate on the enabled bit. When t.enabled is false,
    # short-circuits match_trigger, apply_effect, and notify — no side effects.
    # Reads off the already-fetched struct row — no extra ETS lookup.
    if t.enabled do
      case match_trigger(t, seg) do
        {:match, captures} ->
          new_seg = apply_effect(t, acc, captures)
          # Phase 05.3 D-01 (CR-01) — for :conditional effects, apply_effect/3
          # already invoked the user's handler synchronously via
          # GenServer.call(plugin_pid, {:resolve_conditional, id, ctx, seg}). The D-25
          # notify cast would re-fire the same handler asynchronously via the
          # macro-injected handle_info({:trigger_match, ...}) clause — running
          # side effects twice. Skip notify for :conditional. Other effects
          # (:none | :gag | {:replace, fn}) still fire the cast per D-25.
          unless t.effect == :conditional, do: notify(t, captures, new_seg, conn_pid)
          new_seg

        :no_match ->
          acc
      end
    else
      acc
    end
  end

  # LO-03 — catch-all. The two clauses above cover every shape the
  # registration paths produce (chain-marker maps + %Eclipse.Trigger{}
  # structs). A malformed bucket row would otherwise crash the conn
  # process with FunctionClauseError. Log + skip preserves the
  # connection; the malformed row stays put for an operator to inspect.
  defp apply_trigger(other, acc, _seg, _conn_pid) do
    Logger.warning(
      "Eclipse.Middleware.TriggerDispatcher: unrecognized bucket row " <>
        "#{inspect(other)} — skipping (LO-03)"
    )

    acc
  end

  # ---------------------------------------------------------------------------
  # GenServer lifecycle — named registration + handle_continue table creation
  # ---------------------------------------------------------------------------

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Observability helper (Plan 04B — REVIEWS suggestion, opencode + gemini).

  Returns the current count of active cursor rows in `:eclipse_chain_cursors`.
  Useful diagnostic for the prompt-boundary memory bound: a chain that never
  completes AND never reset_on_prompt-clears will leave cursors accumulating;
  `count_cursors/0` makes this visible.
  """
  @spec count_cursors() :: non_neg_integer()
  def count_cursors do
    GenServer.call(__MODULE__, :count_cursors)
  end

  @impl GenServer
  def init(_opts) do
    # NOTE: TriggerDispatcher does NOT register in Eclipse.PluginRegistry.
    # PluginRegistry holds plugin processes; TriggerDispatcher is middleware
    # infrastructure (always-on, single instance, named via GenServer.start_link
    # name: __MODULE__). Plan 06 will introduce a separate Eclipse.MiddlewareRegistry
    # if discovery becomes necessary; for now, named-process lookup via
    # `Process.whereis/1` is sufficient and keeps PluginManager's plugin-only
    # iteration semantics intact.

    state = %{
      # %{owner_pid => monitor_ref}
      monitors: %{},
      # %{owner_pid => MapSet.of({direction, source, id})} — Plan 04A migration
      owners_index: %{},
      # HI-02 — chain skeletons live in @chain_skeletons_table (ETS), not GS
      # state. Removed: `chain_skeletons: %{}` GS-state field.
      # Phase 6 Plan 04B (D-02) — %{conn_pid => monitor_ref} for cursor cleanup on conn drop
      conn_monitors: %{},
      # HI-03 — `conns_index` GS-state mirror of @cursor_index_table is gone.
      # The ETS table is now keyed by {conn_pid, owner, chain_id} with no
      # value (single-key writes from conn processes; single-key deletes from
      # the dispatcher cast); no in-memory mirror is needed and the
      # cross-process read-modify-write race is gone.
      # ME-05 — `cursor_count` GS-state field retired. count_cursors/0
      # now reads `:ets.info(@cursor_table, :size)` lazily — single ETS
      # round-trip, always exact. The previous max-floor bookkeeping was
      # masking the HI-03 race (since fixed); a counter that drifts has
      # no observability value once the underlying race is gone.
      __eclipse__: %{name: :trigger_dispatcher, deps: []}
    }

    {:ok, state, {:continue, :create_tables}}
  end

  @impl GenServer
  def handle_continue(:create_tables, state) do
    base = [:named_table, :public, :set, {:read_concurrency, true}]
    cursor_opts_extra = [{:write_concurrency, true}]

    pm = Process.whereis(Eclipse.PluginManager)

    opts =
      case pm do
        nil -> base
        pid when is_pid(pid) -> [{:heir, pid, nil} | base]
      end

    Enum.each(@trigger_tables, fn name ->
      drop_old_then_create(name, opts, pm)
    end)

    # Plan 04B — cursor table gets write_concurrency because cursors are
    # written from connection processes (not just the dispatcher).
    drop_old_then_create(@cursor_table, cursor_opts_extra ++ opts, pm)

    # HI-03 — cursor-index table is now `ordered_set` keyed by
    # {conn_pid, owner, chain_id} with no value, eliminating the
    # MapSet read-modify-write race between conn-process inserts and
    # dispatcher-cast deletes. write_concurrency: true is still applied
    # — multiple conn processes still write to disjoint keys.
    cursor_index_opts =
      [:named_table, :public, :ordered_set, {:read_concurrency, true}, {:write_concurrency, true}]

    cursor_index_opts =
      case pm do
        nil -> cursor_index_opts
        pid when is_pid(pid) -> [{:heir, pid, nil} | cursor_index_opts]
      end

    drop_old_then_create(@cursor_index_table, cursor_index_opts, pm)

    # HI-02 — chain_skeletons table. Single writer (the dispatcher itself
    # via register/unregister/owner-DOWN), many readers (every conn process'
    # cursor walk). read_concurrency only; no write_concurrency needed.
    drop_old_then_create(@chain_skeletons_table, opts, pm)

    {:noreply, state}
  end

  # Phase 05.3 D-08 / D-09 (CR-03 fix) — coordinate heir cleanup before
  # recreating the source-bucketed trigger tables. PluginManager IS the heir;
  # when the dispatcher crashes, the BEAM heir-transfers each table to
  # PluginManager which receives an asynchronous :"ETS-TRANSFER" message. The
  # new dispatcher's handle_continue runs synchronously and may overtake the
  # transfer message — calling :ets.delete/1 directly on a public table from
  # a non-owner process raises :badarg (whole-table delete requires ownership).
  #
  # Solution: when PluginManager is alive (production path), call into it
  # synchronously to drop the table from its own process (where it IS the
  # owner via the transfer). When PluginManager is not running (test mode —
  # trigger_dispatcher_test.exs/triggers_test.exs setup), fall back to direct
  # delete-and-recreate (the dispatcher itself owns the table in that case).
  defp drop_old_then_create(name, opts, pm) do
    case :ets.whereis(name) do
      :undefined ->
        :ets.new(name, opts)

      _existing when is_pid(pm) ->
        # Production path — synchronously coordinate with the heir.
        # 5s timeout is generous; the operation is microseconds.
        :ok = GenServer.call(pm, {:drop_inherited_table, name})
        :ets.new(name, opts)

      _existing ->
        # D-09 test-mode fallback — PluginManager is not running, so the
        # dispatcher itself owned the table on the previous start (no heir).
        # Direct delete + recreate is legal because we ARE the owner.
        #
        # WR-03: TOCTOU note — there is a window between :ets.whereis/1 returning
        # a tid and the :ets.delete/1 call below where the BEAM may have already
        # garbage-collected the table (dead-owner cleanup). Rescue ArgumentError
        # so the subsequent :ets.new/2 can proceed.
        try do
          :ets.delete(name)
        rescue
          ArgumentError -> :ok
        end

        :ets.new(name, opts)
    end
  end

  # ---------------------------------------------------------------------------
  # register / register_chain / unregister / update — D-26 tagged-tuple returns
  # ---------------------------------------------------------------------------

  @impl GenServer
  def handle_call(:count_cursors, _from, state) do
    # ME-05 — lazy read from the cursor table. Eliminates the
    # `state.cursor_count` GS-state field and the `max(...,0)` floor
    # bookkeeping that was masking the HI-03 race (now fixed). Single
    # ETS round-trip; always exact; no incidental drift on owner-DOWN /
    # conn-DOWN / unregister sweeps. WR-08 — `:ets.info(_, :size)`
    # returns `:undefined` if the table doesn't exist yet (handle_continue
    # restart window), violating the `non_neg_integer()` spec; floor to 0.
    {:reply, ets_size(@cursor_table), state}
  end

  def handle_call({:register, %Eclipse.Trigger{} = t}, _from, state) do
    with :ok <- Validation.validate_source_pattern(t),
         :ok <- Validation.validate_effect(t),
         {:ok, table} <- table_for_direction_source(t.direction, t.source),
         :ok <- insert_new(table, t) do
      state2 =
        state
        |> ensure_monitor(t.owner)
        |> index_owner(t.owner, t.direction, t.source, t.id)

      {:reply, {:ok, t.id}, state2}
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  def handle_call({:register_chain, %Eclipse.Chain{} = chain}, _from, state) do
    with :ok <- Validation.validate_chain_shape(chain),
         :ok <- Validation.validate_chain_effect(chain),
         :ok <- Validation.check_chain_duplicate(chain, @chain_skeletons_table),
         [first_step | _] <- chain.steps,
         {:ok, table} <- table_for_direction_source(chain.direction, first_step.source),
         :ok <- Validation.validate_all_chain_steps(chain.steps) do
      # WR-03 — write the skeleton FIRST, then the bucket marker. `process/2`
      # runs in arbitrary connection processes WITHOUT a GenServer hop, so
      # there's a window where a conn could see the bucket marker, look up
      # the skeleton, and get `nil` — chain start silently lost. Skeleton-
      # first ordering closes the window.
      :ets.insert(@chain_skeletons_table, {{chain.owner, chain.id}, chain})

      case insert_chain_row(table, chain, first_step) do
        :ok ->
          state2 =
            state
            |> ensure_monitor(chain.owner)
            |> index_owner(chain.owner, chain.direction, first_step.source, chain.id)

          {:reply, {:ok, chain.id}, state2}

        {:error, _} = err ->
          # Roll back the skeleton if the bucket insert lost a race we
          # didn't catch in check_chain_duplicate/1. Defensive — in practice
          # check_chain_duplicate guards this path, but the rollback keeps
          # the skeleton/bucket invariants aligned regardless.
          :ets.delete(@chain_skeletons_table, {chain.owner, chain.id})
          {:reply, err, state}
      end
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  def handle_call({:unregister, id, owner}, _from, state) do
    case find_and_delete(owner, id) do
      {:ok, direction, source} ->
        # HI-02 — drop skeleton from ETS. (No-op if the row doesn't exist,
        # which is fine for length-1 triggers that never had a skeleton.)
        :ets.delete(@chain_skeletons_table, {owner, id})

        # HI-04 — sweep cursor rows for this chain across all connections.
        # Pre-fix, imperative unregister-while-cursor-active leaked cursor
        # rows for the lifetime of the conn pid (lookup_skeleton would
        # return nil after the skeleton was dropped, but the cursor walk
        # never deleted the orphan row).
        #
        # Phase 6.1 Gap Closure 2026-05-11 — BL-01 silent-drop documentation
        # (Decision G-02). Unregister sweep is INTENTIONALLY silent on
        # `:chain_cancelled` per SPEC Req. 9 amended boundary. The owner
        # explicitly requested unregistration (handle_call({:unregister, id,
        # owner}, ...)) — they are aware the chain is going away and don't
        # need a redundant cancellation notification. Future contributors:
        # do NOT add a `:unregister` reason atom without re-opening the
        # SPEC. Decision G-02 deliberately rejected that proposal (see
        # 06.1-REVIEW.md BL-01 "Fix" alternative). Timer refs (slots 4/5)
        # are still cancelled via match_delete_with_timer_cancel/2 below —
        # silent on Req. 9 only, not silent on Req. 8.
        #
        # 6-tuple cursor row migration (Phase 6.1 Gap Closure 2026-05-11);
        # trailing `:_, :_, :_` are deadline_slot + idle_slot + notify_pid.
        # Slots 4/5 are `{correlation_ref, send_after_ref} | nil` (Plan 05
        # timer refs). Slot 6 (notify_pid) is wildcarded because
        # unregister-sweep is intentionally silent on `:chain_cancelled`
        # per the SPEC Req. 9 amended boundary tightening (Decision G-02 —
        # unregister is a `:DOWN`-class cleanup, not a cancel). Use
        # ChainRunner.match_delete_with_timer_cancel/2 (NOT raw
        # :ets.match_delete) so armed timer refs are cancelled before
        # deletion.
        ChainRunner.match_delete_with_timer_cancel(
          @cursor_table,
          cursor_wildcard_match_spec({:_, owner, id})
        )

        # HI-04 + HI-03 — sweep the matching cursor-index rows in one ETS
        # round-trip. ME-05 — count is no longer tracked in GS state;
        # `count_cursors/0` reads `:ets.info(@cursor_table, :size)` lazily.
        :ets.match_delete(@cursor_index_table, {{:_, owner, id}})

        state2 = unindex_owner_and_demonitor(state, owner, direction, source, id)

        {:reply, :ok, state2}

      :not_found ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:update, id, owner, fields}, _from, state) do
    case find_existing(owner, id) do
      {:ok, _table, %Eclipse.Trigger{} = existing} ->
        updated = struct(existing, fields)

        with :ok <- Validation.validate_source_pattern(updated),
             :ok <- Validation.validate_effect(updated) do
          if updated.source != existing.source or updated.direction != existing.direction do
            # Cross-bucket migration: delete from old, insert into new.
            # ME-01 — `:ets.insert_new/2` so a colliding `{owner, id}` row
            # already in the target bucket is NOT silently overwritten;
            # the caller gets `{:error, :duplicate}` and the source row
            # stays intact (we only delete from the old bucket on success).
            {:ok, old_table} = table_for_direction_source(existing.direction, existing.source)
            {:ok, new_table} = table_for_direction_source(updated.direction, updated.source)

            if :ets.insert_new(new_table, {{owner, id}, updated}) do
              :ets.delete(old_table, {owner, id})

              state2 =
                state
                |> unindex_owner(owner, existing.direction, existing.source, id)
                |> index_owner(owner, updated.direction, updated.source, id)

              # Pitfall 7: do NOT touch monitors — same owner pid, existing
              # monitor ref still valid.
              {:reply, :ok, state2}
            else
              {:reply, {:error, :duplicate}, state}
            end
          else
            # Same bucket: in-place upsert.
            {:ok, table} = table_for_direction_source(existing.direction, existing.source)
            :ets.insert(table, {{owner, id}, updated})
            {:reply, :ok, state}
          end
        else
          {:error, _} = err -> {:reply, err, state}
        end

      :not_found ->
        {:reply, {:error, :not_found}, state}
    end
  end

  # Phase 6.2 Plan 04 — full {:set_enabled, id, owner, bool} handler.
  # Replaces the Plan 03 minimal deviation. Handles BOTH %Eclipse.Trigger{} rows
  # AND chain-marker maps (D-06 chain-marker-aware bucket scan). For chain-marker
  # rows, also flips the corresponding skeleton in :eclipse_chain_skeletons
  # (Pitfall 6 drift defense — without this, the skeleton stays enabled: true
  # while the marker has enabled: false, causing restart / re-registration to
  # see the stale skeleton-enabled state).
  def handle_call({:set_enabled, id, owner, bool}, _from, state) do
    Enum.find_value(@trigger_tables, {:reply, {:error, :not_found}, state}, fn table ->
      case :ets.lookup(table, {owner, id}) do
        [{_key, %Eclipse.Trigger{} = t}] ->
          :ets.insert(table, {{owner, id}, %{t | enabled: bool}})
          {:reply, :ok, state}

        [{_key, %{__chain__: true} = marker}] ->
          :ets.insert(table, {{owner, id}, %{marker | enabled: bool}})

          # Pitfall 6: skeleton drift defense — flip the chain skeleton too
          # so that enabled state is consistent across marker + skeleton.
          case :ets.lookup(@chain_skeletons_table, {owner, id}) do
            [{_, %Eclipse.Chain{} = chain}] ->
              :ets.insert(@chain_skeletons_table, {{owner, id}, %{chain | enabled: bool}})

            _ ->
              :ok
          end

          {:reply, :ok, state}

        _ ->
          nil
      end
    end)
  end

  # Phase 6.2 Plan 04 — {:set_enabled_all, owner, bool} bulk lifecycle flip.
  # Walks all 6 direction-tagged ETS buckets and flips every row owned by the
  # given pid unconditionally (D-17 — no read-compare; always rewrites so the
  # call is idempotent). Also flips the chain skeletons table (Pitfall 7 drift
  # defense). Always returns :ok regardless of how many rows were changed.
  def handle_call({:set_enabled_all, owner, bool}, _from, state) do
    Enum.each(@trigger_tables, fn table ->
      :ets.foldl(
        fn
          {{^owner, _id} = key, %Eclipse.Trigger{} = t}, _acc ->
            :ets.insert(table, {key, %{t | enabled: bool}})
            :ok

          {{^owner, _id} = key, %{__chain__: true} = m}, _acc ->
            :ets.insert(table, {key, %{m | enabled: bool}})
            :ok

          _other, acc ->
            acc
        end,
        :ok,
        table
      )
    end)

    # Pitfall 7: also flip every chain skeleton owned by the target pid
    :ets.foldl(
      fn
        {{^owner, _id} = key, %Eclipse.Chain{} = chain}, _acc ->
          :ets.insert(@chain_skeletons_table, {key, %{chain | enabled: bool}})
          :ok

        _other, acc ->
          acc
      end,
      :ok,
      @chain_skeletons_table
    )

    {:reply, :ok, state}
  end

  # Phase 6.2 Plan 04 — {:arm_one_shot, id, owner, kind} arming handler.
  # Serialized read-modify-write inside the GenServer (race-free per D-05 and
  # the Anti-Pattern: hand-rolled read-modify-write warning in RESEARCH.md).
  #
  # Five pattern-match branches in priority order per PLAN.md Task 1 action:
  #   1. %Eclipse.Trigger{effect: :conditional} — reject (Req 9)
  #   2. %Eclipse.Trigger{} — arm (Req 8, last-call-wins)
  #   3. %{__chain__: true, effect: :conditional} — reject (Req 9 parallel guard)
  #   4. %{__chain__: true, step_count: 1} — arm length-1 chain marker (D-15 + D-18)
  #   5. %{__chain__: true} (step_count > 1) — reject with :requires_length_1 (Req 11)
  #
  # D-18: :arm_one_shot on a chain-marker writes original_effect onto the
  # bucket-walk marker ONLY — the skeleton in :eclipse_chain_skeletons is NOT
  # touched (runtime stash lives on the live marker only; skeleton stays at
  # its registration-time effect).
  def handle_call({:arm_one_shot, id, owner, kind}, _from, state) do
    Enum.find_value(@trigger_tables, {:reply, {:error, :not_found}, state}, fn table ->
      case :ets.lookup(table, {owner, id}) do
        [{_key, %Eclipse.Trigger{effect: :conditional}}] ->
          # Branch 1: conditional triggers cannot have one-shot effects layered
          # on top (Req 9) — two competing effect-decisions per match.
          {:reply, {:error, :incompatible_with_conditional}, state}

        [{_key, %Eclipse.Trigger{} = t}] ->
          # Branch 2: arm the trigger. Last-call-wins on kind; preserve
          # original_effect from FIRST arm so the eventual revert returns
          # to the actual pre-arming effect, not to an intermediate one-shot.
          original = if t.original_effect != nil, do: t.original_effect, else: t.effect
          updated = %{t | effect: kind, original_effect: original}
          :ets.insert(table, {{owner, id}, updated})
          {:reply, :ok, state}

        [{_key, %{__chain__: true, effect: :conditional} = _marker}] ->
          # Branch 3: same :conditional rejection for chain-marker rows.
          {:reply, {:error, :incompatible_with_conditional}, state}

        [{_key, %{__chain__: true, step_count: 1, effect: cur_effect}}]
        when cur_effect == :gag_once or
               (is_tuple(cur_effect) and tuple_size(cur_effect) == 2 and
                  elem(cur_effect, 0) == :replace_once) ->
          # WR-02 fix: Branch 4a — the chain was registered with a one-shot
          # effect (e.g. UAT-11 / register_chain with effect: :gag_once).
          # marker.original_effect is nil, so the existing arming logic would
          # stash cur_effect (itself a one-shot) as the "original" — the
          # revert would no-op, leaving the chain one-shot-armed forever.
          # Reject the re-arm with a specific tagged error so the caller can
          # treat this as a misregistration. Skeleton's effect stays put.
          {:reply, {:error, :already_one_shot}, state}

        [{_key, %{__chain__: true, step_count: 1} = marker}] ->
          # Branch 4: length-1 chain marker — arm the bucket-walk marker
          # (D-15 + D-18). Mirrors the Trigger branch above for last-call-wins
          # and original_effect preservation. Skeleton NOT touched (D-18 — the
          # runtime stash lives only on the live marker; skeleton stays at its
          # registration-time effect so restart clears the one-shot state).
          original =
            if marker.original_effect != nil, do: marker.original_effect, else: marker.effect

          updated_marker = %{marker | effect: kind, original_effect: original}
          :ets.insert(table, {{owner, id}, updated_marker})
          {:reply, :ok, state}

        [{_key, %{__chain__: true} = _marker}] ->
          # Branch 5: length-N chain marker (step_count > 1) — one-shot effects
          # are length-1-only per SPEC Req 11.
          {:reply, {:error, :requires_length_1}, state}

        _ ->
          nil
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Plan 04B — cursor-write + cursor-delete casts (serialize state mutations)
  # ---------------------------------------------------------------------------

  @impl GenServer
  def handle_cast({:cursor_started, _marker, conn_pid, _ctx}, state) do
    # The cursor + cursor-index ETS rows were ALREADY written inline by
    # maybe_start_chain (D-01 hot path). This cast monitors the conn pid
    # so its eventual :DOWN sweeps the leftover cursor rows. HI-03 —
    # `conns_index` GS-state mirror is gone; the source of truth for
    # "what cursors does this conn pid have?" is `:ets.match` on
    # `@cursor_index_table`. ME-05 — `cursor_count` GS-state field is
    # gone; count_cursors/0 reads `:ets.info(@cursor_table, :size)`.
    new_conn_monitors =
      case Map.get(state.conn_monitors, conn_pid) do
        nil ->
          ref = Process.monitor(conn_pid)
          Map.put(state.conn_monitors, conn_pid, ref)

        _existing ->
          state.conn_monitors
      end

    {:noreply, %{state | conn_monitors: new_conn_monitors}}
  end

  def handle_cast({:cursor_deleted, {conn_pid, owner, chain_id}}, state) do
    # HI-03 — single-key delete. No more MapSet read-modify-write; no
    # cross-process race. The conn-process inserter wrote
    # `{{conn_pid, owner, chain_id}}`; this delete removes that exact row.
    # ME-05 — no cursor_count bookkeeping; the cursor table itself is
    # the source of truth.
    :ets.delete(@cursor_index_table, {conn_pid, owner, chain_id})
    {:noreply, state}
  end

  # ---------------------------------------------------------------------------
  # Process.monitor cleanup (D-23) — :DOWN handler walks owners_index across
  # all six direction-tagged source-bucket tables. Plan 04B adds a parallel
  # branch for conn pids: cursor + cursor-index sweep on connection drop.
  # ---------------------------------------------------------------------------

  @impl GenServer
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    # A pid can hold TWO independent monitors (one per role): owner of its
    # own chains AND conn for some other plugin's chains. Each
    # `Process.monitor/1` returns a unique ref, so on process death the BEAM
    # delivers TWO separate `:DOWN` messages — one per ref. We handle each
    # message with two independent ref checks (instead of a `cond` that
    # would otherwise pick only the first matching branch) so the code reads
    # uniformly regardless of which ref arrived first and stays defensive
    # against future refactors that might collapse the two monitor maps
    # into one. (PR 19 third-pass INFO-2 — the original WR-09 commit
    # message attributed a cursor leak to the old `cond`; the actual
    # semantics are that the two refs arrive separately and the old `cond`
    # handled both correctly across the two messages. The split-if shape
    # is still preferred for the defensiveness reason above.)
    state =
      if Map.get(state.monitors, pid) == ref do
        cleanup_owner_down(pid, state)
      else
        state
      end

    state =
      if Map.get(state.conn_monitors, pid) == ref do
        cleanup_conn_down(pid, state)
      else
        state
      end

    {:noreply, state}
  end

  def handle_info({:"ETS-TRANSFER", _table, _from, _heir_data}, state) do
    # We're not the heir — PluginManager is. Ignore stray transfers.
    {:noreply, state}
  end

  # Phase 6.1 SPEC Req. 11 — timer-ref race contract.
  #
  # Timer messages carry the `corr_ref` (make_ref/0 token) under which they
  # were armed. The cursor row's slot 4 (for `:absolute_timeout`) or slot 5
  # (for `:idle_timeout`) holds a `{corr_ref, sa_ref} | nil` tuple. The
  # handler matches the slot's `corr_ref` against the message's `corr_ref`:
  #
  #   * On corr_ref MATCH: this is a genuine fire — call
  #     `ChainRunner.delete_cursor/2` and on the `:deleted` return, emit
  #     `{:chain_cancelled, chain_id, reason}` to the cursor-row-cached
  #     `notify_pid` (slot 6). Gap Closure 2026-05-11 (BL-02 fix per
  #     Decision G-01) — `notify_pid` was cached at cursor-insert time so
  #     the emission does not depend on the chain skeleton still existing;
  #     closes the race window where a concurrent owner-:DOWN could have
  #     swept the skeleton between this lookup and the emission. On
  #     `:already_deleted` (concurrent cancel_on / :DOWN / natural
  #     completion) drop silently to enforce SPEC Req. 9's
  #     single-notification contract (review amendment 3 / OpenCode
  #     MEDIUM).
  #
  #   * On corr_ref MISMATCH: the slot was re-armed (advance generated
  #     a new corr_ref) or is now `nil` (delete cleared it). The
  #     in-flight stale message is dropped silently per SPEC Req. 11.
  #
  #   * On `[]` lookup (row already gone): drop silently — the row was
  #     deleted between `Process.send_after/3` arming and this message
  #     dispatch, and `Process.cancel_timer/1` lost the race.
  def handle_info({:cursor_timeout, key, msg_corr_ref, reason}, state)
      when reason in [:absolute_timeout, :idle_timeout] do
    case :ets.lookup(@cursor_table, key) do
      [{^key, _step_idx, _ctx, deadline_slot, idle_slot, notify_pid}] ->
        slot =
          case reason do
            :absolute_timeout -> deadline_slot
            :idle_timeout -> idle_slot
          end

        case slot do
          {^msg_corr_ref, _sa_ref} ->
            # Gap Closure 2026-05-11 (BL-02 fix per Decision G-01) —
            # emit {:chain_cancelled, chain_id, reason} from the cached
            # notify_pid in slot 6 of the cursor row. The chain_id is the
            # third element of `key` (which is the canonical
            # `{conn_pid, owner, chain_id}` shape). This bypass of
            # `ChainRunner.lookup_skeleton/2` + `notify_chain_cancelled/2`
            # closes the BL-02 race window: a concurrent owner-:DOWN
            # sweep that drops the skeleton between the cursor lookup and
            # the notification step can no longer silently lose this
            # message — the notify_pid was cached at cursor-insert time
            # and is available even with no chain skeleton.
            #
            # The `:deleted | :already_deleted` discriminator (review
            # amendment 3 / OpenCode MEDIUM) is preserved: only `:deleted`
            # emits the notification, so a concurrent conn-process
            # cancel_on path that already deleted the row + already
            # notified (via `notify_chain_cancelled(chain, :cancel_on)`
            # at the cursor walk's cancel arm) does NOT trigger a
            # duplicate emission here.
            {_conn_pid, _owner, chain_id} = key

            case ChainRunner.delete_cursor(key, @cursor_table) do
              :deleted ->
                if is_pid(notify_pid) do
                  send(notify_pid, {:chain_cancelled, chain_id, reason})
                end

              :already_deleted ->
                :ok
            end

          _ ->
            # Stale: slot is `nil` (delete already cleared it) OR the
            # slot's corr_ref differs from the message's (re-armed by
            # `update_cursor/7` after a real advance). Drop silently
            # per SPEC Req. 11.
            :ok
        end

      [] ->
        # Cursor already deleted (natural completion / cancel_on /
        # :DOWN sweep / prompt-flush). Drop silently per Req. 11.
        :ok
    end

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # Phase 6.1 Gap Closure 2026-05-11 — BL-01 silent-drop documentation
  # (Decision G-02).
  #
  # Owner-:DOWN cursor sweep is INTENTIONALLY silent on
  # `:chain_cancelled` per SPEC Req. 9 amended boundary (see
  # .planning/phases/06.1-.../06.1-SPEC.md "## SPEC Amendment
  # 2026-05-11 — Gap Closure" §Req. 9 boundary tightening). The five
  # silent paths are: natural completion, conn-:DOWN cleanup, owner-
  # :DOWN cleanup (this site), unregister sweep, and prompt-flush
  # sweep. The three reasons that DO emit `:chain_cancelled` are
  # `:cancel_on`, `:absolute_timeout`, `:idle_timeout` only.
  #
  # Rationale: the notify target for declarative chains is typically
  # the owner pid itself (which is already dying when this code runs).
  # For imperative chains where notify is an external monitor pid, the
  # message is also correctly dropped per the SPEC's :DOWN exclusion —
  # owner-death is a connection-level event, not a chain-author
  # concern. We use match_delete_with_timer_cancel/2 for the bulk
  # delete so armed timer refs (slots 4/5) are still cancelled per
  # Req. 8 — silent on Req. 9 only, not silent on Req. 8.
  #
  # Future contributors: do NOT add a `:owner_down` reason atom
  # without re-opening the SPEC. Decision G-02 deliberately rejected
  # that proposal (see 06.1-REVIEW.md BL-01 "Fix" alternative).
  #
  # WR-03 cursor-resurrection window: in the brief interleaving where
  # a conn process is mid-`maybe_start_chain` (past the bucket lookup
  # but not yet at `:ets.insert_new`) and inserts a fresh cursor row
  # AFTER this sweep ran, the new cursor will reference a chain whose
  # skeleton is about to be deleted in this same handler (the
  # `:ets.match_delete(@chain_skeletons_table, ...)` call below). The
  # cursor walk's `is_nil(chain) arm` at trigger_dispatcher.ex (the
  # first arm of the cond inside the cursor walk's `:ets.lookup`
  # branch) cleans up the orphan cursor on its next visit. The fix
  # proposed in REVIEW WR-03 (delete skeletons FIRST, then cursors)
  # is a valid alternative; the current sequence is preserved because
  # the cursor-walk `is_nil(chain) arm` already closes the window
  # observably.
  defp cleanup_owner_down(pid, state) do
    owned = Map.get(state.owners_index, pid, MapSet.new())

    Enum.each(owned, fn {direction, source, id} ->
      {:ok, table} = table_for_direction_source(direction, source)
      :ets.delete(table, {pid, id})
    end)

    # Defensive fallback: if the index drifted (shouldn't, but cheap
    # insurance), match-delete by pid in every trigger bucket. Cursor +
    # cursor-index + chain-skeletons tables have different key shapes
    # and are swept explicitly below.
    Enum.each(@trigger_tables, fn t -> :ets.match_delete(t, {{pid, :_}, :_}) end)

    # HI-04 — gather chain ids owned by `pid` from the ETS skeleton table
    # BEFORE deleting them; we need them for the cursor sweep below.
    chain_ids_for_owner =
      :ets.match(@chain_skeletons_table, {{pid, :"$1"}, :_})
      |> Enum.map(fn [chain_id] -> chain_id end)

    # HI-04 — sweep cursor rows for each chain owned by the dying pid.
    # 6-tuple cursor row migration (Phase 6.1 Gap Closure 2026-05-11);
    # trailing `:_, :_, :_` are deadline_slot + idle_slot + notify_pid.
    # Slots 4/5 are `{correlation_ref, send_after_ref} | nil` (Plan 05
    # timer refs). Slot 6 (notify_pid) is wildcarded because owner-:DOWN
    # sweep is intentionally silent on `:chain_cancelled` per the SPEC
    # Req. 9 amended boundary tightening (Decision G-02 — owner :DOWN is
    # a `:DOWN`-class cleanup, not a cancel). Use
    # ChainRunner.match_delete_with_timer_cancel/2 (NOT raw
    # :ets.match_delete) so armed timer refs are cancelled before
    # deletion.
    Enum.each(chain_ids_for_owner, fn chain_id ->
      ChainRunner.match_delete_with_timer_cancel(
        @cursor_table,
        cursor_wildcard_match_spec({:_, pid, chain_id})
      )
    end)

    # HI-04 + HI-03 — purge `{*, pid, *}` entries from @cursor_index_table.
    :ets.match_delete(@cursor_index_table, {{:_, pid, :_}})

    # HI-02 — drop chain skeletons owned by this pid.
    :ets.match_delete(@chain_skeletons_table, {{pid, :_}, :_})

    %{
      state
      | monitors: Map.delete(state.monitors, pid),
        owners_index: Map.delete(state.owners_index, pid)
    }
  end

  # WR-08 — `:ets.info(table, :size)` returns `:undefined` if the table
  # doesn't exist (handle_continue hasn't run, restart window, etc.).
  # Floor to 0 so the public `count_cursors/0` spec (`non_neg_integer()`)
  # holds even in degenerate states.
  defp ets_size(table) do
    case :ets.info(table, :size) do
      :undefined -> 0
      n when is_integer(n) and n >= 0 -> n
    end
  end

  # IN-03 — single source of truth for the 6-tuple cursor-row wildcard
  # match spec used by every bulk cursor sweep (unregister, owner :DOWN,
  # conn :DOWN). `key_tuple` is the 3-element cursor key
  # `{conn_pid_or_wildcard, owner_or_wildcard, chain_id_or_wildcard}`
  # — the caller fixes the slots it needs to match and wildcards the
  # rest. The trailing five slots (step_index, ctx, deadline_slot,
  # idle_slot, notify_pid) are always wildcarded for bulk sweeps; slots
  # 4/5 are rewritten to bound vars by ChainRunner.inject_ref_vars/1 so
  # armed timer refs can be cancelled before the row is deleted.
  defp cursor_wildcard_match_spec(key_tuple) when tuple_size(key_tuple) == 3 do
    {key_tuple, :_, :_, :_, :_, :_}
  end

  defp cleanup_conn_down(pid, state) do
    # Plan 04B (D-02) — connection process died; sweep all cursors for it.
    # HI-03 — cursor-index is keyed by {conn_pid, owner, chain_id}; one
    # ETS match_delete drops every row whose first key element is the
    # dying conn pid.
    #
    # 6-tuple cursor row migration (Phase 6.1 Gap Closure 2026-05-11);
    # trailing `:_, :_, :_` are deadline_slot + idle_slot + notify_pid
    # (slot 6 = chain.notify cached at insert; see SPEC.md Req. 8 amended).
    # Conn-:DOWN sweep is intentionally silent on `:chain_cancelled` per
    # the SPEC Req. 9 amended boundary (Decision G-02 — conn-:DOWN is a
    # `:DOWN`-class cleanup, not a cancel). Use
    # ChainRunner.match_delete_with_timer_cancel/2 so armed timer refs are
    # cancelled before deletion. The companion match_delete on
    # @cursor_index_table stays unchanged — the cursor-index table is
    # key-only and does NOT carry timer refs.
    ChainRunner.match_delete_with_timer_cancel(
      @cursor_table,
      cursor_wildcard_match_spec({pid, :_, :_})
    )

    :ets.match_delete(@cursor_index_table, {{pid, :_, :_}})

    Map.update!(state, :conn_monitors, &Map.delete(&1, pid))
  end

  # Phase 6.2 — promoted to `def` with @doc false so chain_runner.ex can call it
  # cross-module for the one-shot chain-marker revert path (D-15 + Task 3).
  @doc false
  def table_for_direction_source(:server, :line), do: {:ok, @server_line_table}
  def table_for_direction_source(:server, :prompt), do: {:ok, @server_prompt_table}
  def table_for_direction_source(:server, :gmcp), do: {:ok, @server_gmcp_table}
  def table_for_direction_source(:client, :line), do: {:ok, @client_line_table}
  def table_for_direction_source(:client, :prompt), do: {:ok, @client_prompt_table}
  def table_for_direction_source(:client, :gmcp), do: {:ok, @client_gmcp_table}
  def table_for_direction_source(_, _), do: {:error, :invalid_pattern}

  defp insert_new(table, %Eclipse.Trigger{owner: owner, id: id} = t) do
    case :ets.insert_new(table, {{owner, id}, t}) do
      true -> :ok
      false -> {:error, :duplicate}
    end
  end

  # All chains (length-1 or length-N) write a chain-marker map. Plan 04B's
  # apply_trigger/4 routes markers through maybe_start_chain/3 which writes a
  # cursor row keyed by {conn_pid, owner, chain_id}; cursor advance then drives
  # the M-1 state machine. Length-1 chains complete on their first matching
  # segment (step_count == 1) — D-03's "fast path" semantics fall out of the
  # cursor machinery automatically: insert cursor + immediately
  # complete_chain/5 + delete cursor (the terminator IS the only step).
  defp insert_chain_row(table, %Eclipse.Chain{} = chain, first_step) do
    marker = %{
      __chain__: true,
      chain_id: chain.id,
      step_count: chain.step_count,
      owner: chain.owner,
      source: first_step.source,
      direction: chain.direction,
      pattern: first_step.pattern,
      effect: chain.effect,
      notify: chain.notify,
      # Phase 6.2 Req 2: carry the chain's lifecycle flag so the hot-path
      # bucket walk can gate dispatch without re-fetching the skeleton.
      enabled: chain.enabled,
      # Phase 6.2 D-18: one-shot stash lives on the marker MAP (not the Chain
      # STRUCT); initialised to nil (no one-shot pending).
      original_effect: nil
    }

    case :ets.insert_new(table, {{chain.owner, chain.id}, marker}) do
      true -> :ok
      false -> {:error, :duplicate}
    end
  end

  # find_existing and find_and_delete walk only the 6 direction-tagged
  # trigger buckets (`@trigger_tables`). The cursor / cursor-index / chain-
  # skeletons tables have different key shapes (3-tuples / single-pid /
  # 2-tuples) so `:ets.lookup(table, {owner, id})` would never match —
  # ME-02 narrowed the iteration to skip those wasted ETS round-trips.
  # Chain markers (which are NOT %Eclipse.Trigger{}) are skipped in
  # `find_existing` — it returns only Trigger structs, so update/2 against
  # a chain-marker key is :not_found. Chains use the
  # `:eclipse_chain_skeletons` ETS table for their own registration
  # lifecycle (HI-02).
  defp find_existing(owner, id) do
    Enum.find_value(@trigger_tables, :not_found, fn table ->
      case :ets.lookup(table, {owner, id}) do
        [{_key, %Eclipse.Trigger{} = t}] -> {:ok, table, t}
        _ -> nil
      end
    end)
  end

  # find_and_delete returns (direction, source) for the deleted row's bucket
  # so the caller can update owners_index correctly. ME-02 — iterates the
  # 6 trigger buckets only.
  defp find_and_delete(owner, id) do
    Enum.find_value(@trigger_tables, :not_found, fn table ->
      case :ets.take(table, {owner, id}) do
        [{_key, %Eclipse.Trigger{source: source, direction: direction}}] ->
          {:ok, direction, source}

        [{_key, %{__chain__: true, source: source, direction: direction}}] ->
          {:ok, direction, source}

        _ ->
          nil
      end
    end)
  end

  defp ensure_monitor(state, pid) do
    case Map.get(state.monitors, pid) do
      nil ->
        ref = Process.monitor(pid)
        %{state | monitors: Map.put(state.monitors, pid, ref)}

      _existing ->
        state
    end
  end

  defp index_owner(state, pid, direction, source, id) do
    owned = Map.get(state.owners_index, pid, MapSet.new())

    %{
      state
      | owners_index: Map.put(state.owners_index, pid, MapSet.put(owned, {direction, source, id}))
    }
  end

  defp unindex_owner(state, pid, direction, source, id) do
    owned = Map.get(state.owners_index, pid, MapSet.new())
    new_owned = MapSet.delete(owned, {direction, source, id})

    if MapSet.size(new_owned) == 0 do
      %{state | owners_index: Map.delete(state.owners_index, pid)}
    else
      %{state | owners_index: Map.put(state.owners_index, pid, new_owned)}
    end
  end

  # Phase 05.3 D-25 (IN-05) — demonitor variant for the unregister path.
  # When the LAST trigger for an owner is unregistered, drop the monitor too.
  # DO NOT use this from the update/2 cross-bucket path — that path immediately
  # re-indexes the same owner pid via index_owner, and demonitoring here would
  # orphan the new entry's owner.
  defp unindex_owner_and_demonitor(state, pid, direction, source, id) do
    owned = Map.get(state.owners_index, pid, MapSet.new())
    new_owned = MapSet.delete(owned, {direction, source, id})

    if MapSet.size(new_owned) == 0 do
      case Map.get(state.monitors, pid) do
        nil ->
          :ok

        ref when is_reference(ref) ->
          Process.demonitor(ref, [:flush])
      end

      %{
        state
        | owners_index: Map.delete(state.owners_index, pid),
          monitors: Map.delete(state.monitors, pid)
      }
    else
      %{state | owners_index: Map.put(state.owners_index, pid, new_owned)}
    end
  end

  # ---------------------------------------------------------------------------
  # Match + apply effect + notify
  # ---------------------------------------------------------------------------

  # GMCP prefix match per Pitfall 6 + REVIEW REVISION (Concern #3 three-way regression):
  # 'Char' matches 'Char.Vitals' AND 'Char.Items.List' AND 'Char' (exact);
  # 'Char' does NOT match 'NotChar.X' (substring confusion) NOR 'Charisma.Foo'
  # (prefix-without-dot confusion). The dot-suffix guard rules them out.
  defp match_trigger(
         %Eclipse.Trigger{source: :gmcp, pattern: prefix},
         %Eclipse.Segment{type: :gmcp, header: h}
       )
       when is_binary(h) and is_binary(prefix) do
    if h == prefix or String.starts_with?(h, prefix <> ".") do
      {:match, []}
    else
      :no_match
    end
  end

  defp match_trigger(
         %Eclipse.Trigger{source: src, pattern: %Regex{} = re},
         %Eclipse.Segment{type: src, stripped_text: text}
       )
       when is_binary(text) do
    case Regex.run(re, text, capture: :all_but_first) do
      nil -> :no_match
      captures -> {:match, captures}
    end
  end

  defp match_trigger(_, _), do: :no_match

  # Effect application per D-24 — :gag wins over :replace because :gag and
  # :replace are applied in declaration order and :gag SETS the flag, while
  # :replace DOES NOT clear it. Multiple :replace effects' relative ordering
  # is unspecified for 5.2 (D-24).
  defp apply_effect(%Eclipse.Trigger{effect: :none}, seg, _), do: seg

  defp apply_effect(%Eclipse.Trigger{effect: :gag}, seg, _) do
    %{seg | flags: MapSet.put(seg.flags, :gag)}
  end

  defp apply_effect(%Eclipse.Trigger{effect: {:replace, fun}, id: id}, seg, captures)
       when is_function(fun, 2) do
    # ⚠ HOT-PATH WARNING (REVIEW REVISION + Eclipse.Triggers.@moduledoc):
    # `fun` runs on the connection's hot path. Pure functions only.
    case fun.(captures, seg) do
      new_text when is_binary(new_text) ->
        %{seg | raw_text: new_text, stripped_text: new_text}

      other ->
        # Phase 05.3 D-18 (WR-05) — non-binary returns from {:replace, fn}
        # closures fall through to the unchanged segment with a warning.
        Logger.warning(
          "Eclipse.Middleware.TriggerDispatcher: :replace closure for " <>
            "#{inspect(id)} returned non-binary #{inspect(other)} — segment unchanged"
        )

        seg
    end
  rescue
    # HI-01 — rescue Elixir :error exceptions from user :replace closures so
    # a buggy plugin doesn't crash the connection process.
    e ->
      Logger.warning(
        "Eclipse.Middleware.TriggerDispatcher: :replace closure for " <>
          "#{inspect(id)} raised #{Exception.message(e)} — segment unchanged"
      )

      seg
  catch
    # WR-01 — `rescue` only catches `:error`; `throw` and `exit` from a user
    # closure would still propagate up and crash the connection process.
    # Catch both classes here so plugin-isolation holds for ALL three
    # exception classes.
    kind, value when kind in [:throw, :exit] ->
      Logger.warning(
        "Eclipse.Middleware.TriggerDispatcher: :replace closure for " <>
          "#{inspect(id)} #{kind} #{inspect(value)} — segment unchanged"
      )

      seg
  end

  defp apply_effect(
         %Eclipse.Trigger{effect: :conditional, notify: pid, id: id, source: source},
         seg,
         captures
       )
       when is_pid(pid) do
    # Length-1 trigger: wrap raw regex captures into a single-frame MatchContext
    # so conditional resolvers see the same handler-surface shape as length-N
    # chains and arity-4 reactive handlers. Resolvers pattern-match on
    # `frames` for positional captures or on `merged` for named captures.
    ctx = %MatchContext{
      frames: [
        %Frame{step_index: 1, step: :match, captures: captures, raw_text: seg.raw_text}
      ]
    }

    case GenServer.call(
           pid,
           {:resolve_conditional, id, ctx, seg},
           @conditional_timeout
         ) do
      {effect, _new_state} when effect in [:none, :gag] ->
        apply_effect(wrap_resolved_effect(id, source, pid, effect), seg, captures)

      {{:replace, _} = effect, _new_state} ->
        # WR-04: notification is intentionally suppressed — see moduledoc.
        apply_effect(wrap_resolved_effect(id, source, pid, effect), seg, captures)

      other ->
        Logger.warning(
          "Eclipse.Middleware.TriggerDispatcher: conditional resolver returned " <>
            "#{inspect(other)} for #{inspect(id)} on #{inspect(pid)} — fail open (D-22)"
        )

        seg
    end
  catch
    :exit, {:timeout, _} ->
      Logger.warning(
        "Eclipse.Middleware.TriggerDispatcher: conditional resolver timeout for " <>
          "#{inspect(id)} on #{inspect(pid)} (>#{@conditional_timeout}ms) — fail open (D-22)"
      )

      seg

    :exit, reason ->
      Logger.warning(
        "Eclipse.Middleware.TriggerDispatcher: conditional resolver exit " <>
          "#{inspect(reason)} for #{inspect(id)} on #{inspect(pid)} — fail open (D-22)"
      )

      seg
  end

  # Phase 6.2 SPEC Req 7 — one-shot effect clauses.
  # Both apply the corresponding base effect semantics, then atomically revert
  # the trigger row to its pre-arm state via revert_one_shot/1 (D-04 single
  # audit point). The revert fires even when the effect fails (e.g. bad closure
  # return or exception) — predictable cleanup per T-06.2-03-T2.

  defp apply_effect(%Eclipse.Trigger{effect: :gag_once} = t, seg, _captures) do
    out_seg = %{seg | flags: MapSet.put(seg.flags, :gag)}
    revert_one_shot(t)
    out_seg
  end

  defp apply_effect(
         %Eclipse.Trigger{effect: {:replace_once, value_or_fun}, id: id} = t,
         seg,
         captures
       ) do
    out_seg =
      try do
        result =
          if is_function(value_or_fun, 2) do
            value_or_fun.(captures, seg)
          else
            value_or_fun
          end

        case result do
          new_text when is_binary(new_text) ->
            %{seg | raw_text: new_text, stripped_text: new_text}

          other ->
            Logger.warning(
              "Eclipse.Middleware.TriggerDispatcher: :replace_once closure for " <>
                "#{inspect(id)} returned non-binary #{inspect(other)} — segment unchanged"
            )

            seg
        end
      rescue
        e ->
          Logger.warning(
            "Eclipse.Middleware.TriggerDispatcher: :replace_once closure for " <>
              "#{inspect(id)} raised #{Exception.message(e)} — segment unchanged"
          )

          seg
      catch
        kind, value when kind in [:throw, :exit] ->
          Logger.warning(
            "Eclipse.Middleware.TriggerDispatcher: :replace_once closure for " <>
              "#{inspect(id)} #{kind} #{inspect(value)} — segment unchanged"
          )

          seg
      end

    revert_one_shot(t)
    out_seg
  end

  # PR 19 third-pass review (BLOCKER) — catchall for malformed effect shapes.
  # The conditional resolver path at `handle_call({:resolve_conditional, ...})`
  # accepts `{{:replace, _}, state}` without verifying the second tuple element
  # is `is_function(_, 2)`. Without this catchall, a resolver returning
  # `{{:replace, "not_a_fun"}, state}` would recurse through wrap_resolved_effect/4
  # and hit no apply_effect/3 head — FunctionClauseError, conn process crash.
  # Mirrors the chain-side catchall at chain_runner.ex `apply_chain_effect(_, _, seg)`.
  defp apply_effect(%Eclipse.Trigger{effect: other, id: id}, seg, _captures) do
    Logger.warning(
      "Eclipse.Middleware.TriggerDispatcher: unrecognized effect " <>
        "#{inspect(other)} for trigger #{inspect(id)} — segment unchanged"
    )

    seg
  end

  # Phase 6.2 D-04 — single audit point for the atomicity invariant.
  # Accepts either a %Eclipse.Trigger{} struct (Task 2) or a %{__chain__: true}
  # chain-marker map (Task 3 — promoted to `def` with @doc false + @spec so
  # chain_runner.ex can call it cross-module). Each clause:
  #   1. Resolves the bucket table via table_for_direction_source/2 (D-03).
  #   2. Builds the reverted row with `effect: original_effect || :none` (Pitfall 2
  #      defensive `|| :none`) and `original_effect: nil`.
  #   3. Calls :ets.select_replace/2 with a match-spec guard on the captured
  #      stale row tuple, so a concurrent dispatcher-serialized re-arm (which
  #      changed the row between bucket-walk read and revert) is NOT clobbered
  #      by an in-flight revert from the prior arming (CR-02 fix). If the row
  #      no longer matches the captured shape (re-arm raced ahead), the
  #      select_replace returns 0 and the new arming survives intact —
  #      matching the SPEC Req 8 last-call-wins semantics.
  # Returns :ok. The caller (apply_effect/3 and chain_runner's one-shot path) does
  # NOT need to inspect the return value.
  @doc false
  @spec revert_one_shot(Eclipse.Trigger.t() | map()) :: :ok
  def revert_one_shot(%Eclipse.Trigger{owner: owner, id: id, direction: dir, source: src} = t) do
    {:ok, table} = table_for_direction_source(dir, src)
    reverted = %{t | effect: t.original_effect || :none, original_effect: nil}
    # CR-02 fix: lookup the CURRENT row + compare-and-swap only if the
    # one-shot effect tag we expected is still there. If a concurrent
    # dispatcher-serialized re-arm has changed `effect` between the
    # bucket-walk read and this call, skip the revert — the new arming
    # survives intact (SPEC Req 8 last-call-wins semantics).
    #
    # `:ets.update_element/3` is atomic against torn writes; the lookup
    # window above narrows the lost-update race window from
    # "entire bucket walk" to "between lookup and update_element"
    # (microseconds). A re-arm that lands inside that microsecond window
    # is still possible but is many orders of magnitude rarer than the
    # bucket-walk window the SPEC was concerned about.
    expected_effect = t.effect

    case :ets.lookup(table, {owner, id}) do
      [{_key, %Eclipse.Trigger{effect: ^expected_effect}}] ->
        :ets.update_element(table, {owner, id}, {2, reverted})

      _other ->
        # Row deleted, replaced by a different shape, or effect changed
        # (re-arm raced ahead). Leave the current row intact.
        :ok
    end

    :ok
  end

  # Phase 6.2 D-04 / D-15 — generalized revert for chain-marker maps.
  # Accepts %{__chain__: true} marker rows from direction-tagged buckets.
  # The chain skeleton in :eclipse_chain_skeletons is NOT touched per D-18 —
  # only the live bucket-walk marker is reverted (its original_effect is the
  # runtime stash). CR-02 fix: lookup + effect-guarded update_element (same
  # shape as struct clause).
  def revert_one_shot(%{__chain__: true} = marker) do
    owner = marker.owner
    id = marker.chain_id
    dir = marker.direction
    src = marker.source
    {:ok, table} = table_for_direction_source(dir, src)
    reverted = %{marker | effect: marker.original_effect || :none, original_effect: nil}
    expected_effect = marker.effect

    case :ets.lookup(table, {owner, id}) do
      [{_key, %{__chain__: true, effect: ^expected_effect}}] ->
        :ets.update_element(table, {owner, id}, {2, reverted})

      _other ->
        :ok
    end

    :ok
  end

  # Wrap a conditional resolver's returned effect into a synthesised
  # %Eclipse.Trigger{} so apply_effect/3 can pattern-match on the effect tag
  # and dispatch through the same code path used for non-conditional triggers.
  defp wrap_resolved_effect(id, source, owner, effect) do
    %Eclipse.Trigger{
      id: id,
      source: source,
      pattern: dummy_pattern_for(source),
      effect: effect,
      notify: nil,
      owner: owner
    }
  end

  defp dummy_pattern_for(:gmcp), do: ""
  defp dummy_pattern_for(_other), do: ~r//

  # Notification — D-25 cast immediately, regardless of effect outcome.
  # Plan 04B (D-09): 5-tuple envelope {:trigger_match, id, captures, seg, conn_pid}.
  # plugin.ex's existing 4-tuple handle_info clause silently drops the 5-tuple
  # until Plan 05 lands; Plan 04B's verify suite asserts the 5-tuple shape
  # directly via assert_receive (no plugin.ex routing).
  defp notify(%Eclipse.Trigger{notify: nil}, _captures, _seg, _conn_pid), do: :ok

  defp notify(%Eclipse.Trigger{notify: pid, id: id}, captures, seg, conn_pid)
       when is_pid(pid) do
    send(pid, {:trigger_match, id, captures, seg, conn_pid})
    :ok
  end
end
