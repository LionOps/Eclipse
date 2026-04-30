defmodule Eclipse.Middleware.TriggerDispatcher do
  @moduledoc """
  Built-in middleware (Phase 05.2 — Req. 7) — `process/2` walks the matching
  source-bucketed ETS table once per inbound segment, applies effects per
  D-24, and fires notifications per D-25.

  ## Architecture

  This module is BOTH a `use Eclipse.Middleware`-injected `process/2` stage
  AND a named GenServer that owns the trigger registry. The two halves live
  in the same module because they share the source-bucketed ETS tables —
  the GenServer creates the tables (on `handle_continue/2` for heir-ordering
  per Pitfall 3) and serializes register/unregister/update writes;
  `process/2` is a pure function called from the chain runner with no
  GenServer hop on the hot path (D-07).

  ## ETS layout (REVIEW REVISION — Concern #2 latency budget)

  Three named tables — `:eclipse_triggers_line`, `:eclipse_triggers_prompt`,
  `:eclipse_triggers_gmcp` — each `[:named_table, :public, :set,
  {:read_concurrency, true}, {:heir, pluginmanager_pid, nil}]`. Rows keyed
  by `{owner_pid, id}`. `Eclipse.Triggers.all_for_source/1` returns the
  contents of one bucket without filtering (the prior single-table
  `:ets.foldl + filter` design walked every row even when no triggers
  matched the segment's source).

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

  `:conditional` triggers do NOT emit `{:trigger_match, id, captures, seg}`
  notifications regardless of what the resolver returns (`:none`, `:gag`, or
  `{:replace, fun}`). The resolver itself IS the notification mechanism — it
  receives the segment directly via the `{:resolve_conditional, id, captures, seg}`
  call. Adding an async `:trigger_match` cast on top would be double-dispatch.
  Plugin authors who need to observe the resolved effect should read it from
  the `{effect, new_state}` return value of their `handle_call/3` resolver.

  ## Hot-path warning for `{:replace, fn}`

  `apply_effect/3` for `{:replace, fun}` calls `fun.(captures, seg)`
  synchronously inside the chain runner — i.e. inside the
  `Eclipse.ConnectionHandler` process. The chain runner's `try/rescue`
  catches raises but blocking calls (File IO, network IO, GenServer.call)
  STALL the connection. Per `Eclipse.Triggers.@moduledoc` (REVIEW REVISION):
  `:replace` closures MUST NOT block.
  """

  use Eclipse.Middleware,
    name: :trigger_dispatcher,
    direction: [:server],
    priority: 100

  require Logger

  # REVIEW REVISION — three source-bucketed ETS tables (Concern #2 latency budget)
  @line_table :eclipse_triggers_line
  @prompt_table :eclipse_triggers_prompt
  @gmcp_table :eclipse_triggers_gmcp
  @all_tables [@line_table, @prompt_table, @gmcp_table]

  # D-21
  @conditional_timeout 50

  # Override the default-nil from `use Eclipse.Middleware` — TriggerDispatcher
  # owns ETS, so __eclipse_table__/0 returns the canonical "primary" bucket
  # name. PluginManager.middleware_chain/1 in Plan 06 uses this for chain
  # composition; the dispatcher's process/2 ignores its `table` argument
  # and reads all three buckets via `Eclipse.Triggers.all_for_source/1`.
  # NOTE: __eclipse_table__/0 is NOT a behaviour callback — it's an injected
  # accessor with a `defoverridable` default. Do not add @impl annotations.
  def __eclipse_table__, do: @line_table

  # ---------------------------------------------------------------------------
  # Eclipse.Middleware behaviour — pure-function in-path stage (D-07)
  # ---------------------------------------------------------------------------

  @impl Eclipse.Middleware
  def process(%Eclipse.Segment{} = seg, _table) do
    triggers = Eclipse.Triggers.all_for_source(seg.type)

    # Each trigger is matched against the ORIGINAL segment so a `:replace`
    # earlier in the list can't mask matches for later triggers (Pitfall:
    # naive `acc`-threaded matching makes the order of `:gag` vs `:replace`
    # observable, which contradicts D-24's "any :gag wins" semantics).
    # Effects are still ACCUMULATED into `acc` so flags from earlier
    # triggers persist.
    Enum.reduce(triggers, seg, fn t, acc ->
      case match_trigger(t, seg) do
        {:match, captures} ->
          new_seg = apply_effect(t, acc, captures)
          # Phase 05.3 D-01 (CR-01) — for :conditional effects, apply_effect/3
          # already invoked the user's handler synchronously via
          # GenServer.call(plugin_pid, {:resolve_conditional, ...}) at line ~416.
          # The D-25 notify cast would re-fire the same handler asynchronously
          # via the macro-injected handle_info({:trigger_match, ...}) clause —
          # running side effects twice and emitting Logger.warning on every
          # match (because {effect, new_state} doesn't match {:ok, _}).
          # Skip notify for :conditional. Other effects (:none | :gag |
          # {:replace, fn}) still fire the cast per D-25.
          unless t.effect == :conditional, do: notify(t, captures, new_seg)
          new_seg

        :no_match ->
          acc
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # GenServer lifecycle — named registration + handle_continue table creation
  # ---------------------------------------------------------------------------

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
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
      tables: @all_tables,
      # %{owner_pid => monitor_ref}
      monitors: %{},
      # %{owner_pid => MapSet.of({source, id})} — fast :DOWN cleanup
      owners_index: %{},
      __eclipse__: %{name: :trigger_dispatcher, deps: []}
    }

    {:ok, state, {:continue, :create_tables}}
  end

  @impl GenServer
  def handle_continue(:create_tables, state) do
    base = [:named_table, :public, :set, {:read_concurrency, true}]

    pm = Process.whereis(Eclipse.PluginManager)

    opts =
      case pm do
        nil -> base
        pid when is_pid(pid) -> [{:heir, pid, nil} | base]
      end

    Enum.each(@all_tables, fn name ->
      drop_old_then_create(name, opts, pm)
    end)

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
        # so the subsequent :ets.new/2 can proceed. This mirrors the same guard
        # in handle_call({:drop_inherited_table, name}) at line ~614, which covers
        # the production (PluginManager-owned) path. The production path above
        # is protected by PluginManager's own rescue; this rescue covers the
        # test-mode branch that bypasses that handler.
        try do
          :ets.delete(name)
        rescue
          ArgumentError -> :ok
        end

        :ets.new(name, opts)
    end
  end

  # ---------------------------------------------------------------------------
  # register / unregister / update — D-26 tagged-tuple returns
  # ---------------------------------------------------------------------------

  @impl GenServer
  def handle_call({:register, %Eclipse.Trigger{} = t}, _from, state) do
    with :ok <- validate_source_pattern(t),
         :ok <- validate_effect(t),
         {:ok, table} <- table_for_source(t.source),
         :ok <- insert_new(table, t) do
      state2 =
        state
        |> ensure_monitor(t.owner)
        |> index_owner(t.owner, t.source, t.id)

      {:reply, {:ok, t.id}, state2}
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  def handle_call({:unregister, id, owner}, _from, state) do
    case find_and_delete(owner, id) do
      {:ok, source} ->
        # Phase 05.3 D-25 (IN-05) — use the demonitor variant; this is the
        # unregister path where the owner may now have zero remaining triggers.
        state2 = unindex_owner_and_demonitor(state, owner, source, id)
        {:reply, :ok, state2}

      :not_found ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:update, id, owner, fields}, _from, state) do
    case find_existing(owner, id) do
      {:ok, _table, %Eclipse.Trigger{} = existing} ->
        updated = struct(existing, fields)

        with :ok <- validate_source_pattern(updated),
             :ok <- validate_effect(updated) do
          if updated.source != existing.source do
            # Cross-bucket source change: delete from old, insert into new.
            {:ok, old_table} = table_for_source(existing.source)
            :ets.delete(old_table, {owner, id})
            {:ok, new_table} = table_for_source(updated.source)
            :ets.insert(new_table, {{owner, id}, updated})

            state2 =
              state
              |> unindex_owner(owner, existing.source, id)
              |> index_owner(owner, updated.source, id)

            # Pitfall 7: do NOT touch monitors — same owner pid, existing
            # monitor ref still valid.
            {:reply, :ok, state2}
          else
            # Same bucket: in-place upsert.
            {:ok, table} = table_for_source(existing.source)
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

  # ---------------------------------------------------------------------------
  # Process.monitor cleanup (D-23) — :DOWN handler walks owners_index across
  # all three source-bucket tables.
  # ---------------------------------------------------------------------------

  @impl GenServer
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Map.get(state.monitors, pid) do
      ^ref ->
        owned = Map.get(state.owners_index, pid, MapSet.new())

        Enum.each(owned, fn {source, id} ->
          {:ok, table} = table_for_source(source)
          :ets.delete(table, {pid, id})
        end)

        # Defensive fallback: if the index drifted (shouldn't, but cheap
        # insurance), match-delete by pid in every table.
        Enum.each(@all_tables, fn t -> :ets.match_delete(t, {{pid, :_}, :_}) end)

        new_state = %{
          state
          | monitors: Map.delete(state.monitors, pid),
            owners_index: Map.delete(state.owners_index, pid)
        }

        {:noreply, new_state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:"ETS-TRANSFER", _table, _from, _heir_data}, state) do
    # We're not the heir — PluginManager is. Ignore stray transfers.
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp table_for_source(:line), do: {:ok, @line_table}
  defp table_for_source(:prompt), do: {:ok, @prompt_table}
  defp table_for_source(:gmcp), do: {:ok, @gmcp_table}
  defp table_for_source(_), do: {:error, :invalid_pattern}

  defp insert_new(table, %Eclipse.Trigger{owner: owner, id: id} = t) do
    case :ets.insert_new(table, {{owner, id}, t}) do
      true -> :ok
      false -> {:error, :duplicate}
    end
  end

  defp find_existing(owner, id) do
    Enum.find_value(@all_tables, :not_found, fn table ->
      case :ets.lookup(table, {owner, id}) do
        [{_key, %Eclipse.Trigger{} = t}] -> {:ok, table, t}
        [] -> nil
      end
    end)
  end

  defp find_and_delete(owner, id) do
    Enum.find_value(@all_tables, :not_found, fn table ->
      case :ets.take(table, {owner, id}) do
        [{_key, %Eclipse.Trigger{source: source}}] -> {:ok, source}
        [] -> nil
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

  defp index_owner(state, pid, source, id) do
    owned = Map.get(state.owners_index, pid, MapSet.new())
    %{state | owners_index: Map.put(state.owners_index, pid, MapSet.put(owned, {source, id}))}
  end

  defp unindex_owner(state, pid, source, id) do
    owned = Map.get(state.owners_index, pid, MapSet.new())
    new_owned = MapSet.delete(owned, {source, id})

    if MapSet.size(new_owned) == 0 do
      %{state | owners_index: Map.delete(state.owners_index, pid)}
    else
      %{state | owners_index: Map.put(state.owners_index, pid, new_owned)}
    end
  end

  # Phase 05.3 D-25 (IN-05) — demonitor variant for the unregister path.
  # When the LAST trigger for an owner is unregistered, drop the monitor too:
  #   1. Process.demonitor(ref, [:flush]) — releases the monitor and drops any
  #      already-delivered :DOWN message from the mailbox.
  #   2. Remove the pid from state.monitors.
  #   3. Remove the pid from state.owners_index (existing behavior).
  #
  # DO NOT use this from the update/2 cross-bucket path — that path immediately
  # re-indexes the same owner pid via index_owner, and demonitoring here would
  # orphan the new entry's owner (no monitor would refire on later :DOWN).
  defp unindex_owner_and_demonitor(state, pid, source, id) do
    owned = Map.get(state.owners_index, pid, MapSet.new())
    new_owned = MapSet.delete(owned, {source, id})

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

  defp validate_source_pattern(%Eclipse.Trigger{source: s, pattern: %Regex{}})
       when s in [:line, :prompt],
       do: :ok

  defp validate_source_pattern(%Eclipse.Trigger{source: :gmcp, pattern: p})
       when is_binary(p) and byte_size(p) > 0,
       do: :ok

  defp validate_source_pattern(_), do: {:error, :invalid_pattern}

  defp validate_effect(%Eclipse.Trigger{effect: :none}), do: :ok
  defp validate_effect(%Eclipse.Trigger{effect: :gag}), do: :ok
  defp validate_effect(%Eclipse.Trigger{effect: :conditional}), do: :ok

  defp validate_effect(%Eclipse.Trigger{effect: {:replace, fun}}) when is_function(fun, 2),
    do: :ok

  defp validate_effect(_), do: {:error, :invalid_effect}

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
    # `fun` runs on the connection's hot path. Pure functions only. The
    # chain runner's try/rescue catches raises; blocking IO would stall
    # the whole connection.
    #
    # NOTE (IN-02): `seg` here is `acc` — the ACCUMULATED segment from
    # process/2's Enum.reduce, not the original segment that was matched
    # against. This means a {:replace, fn} closure receives the intermediate
    # result of any earlier :replace effects in the trigger list, not the
    # original raw text. This is intentional ("last replace wins on text"),
    # and match decisions always use the original segment (see process/2
    # comment). Plugin authors writing :replace closures should be aware that
    # `seg.raw_text` may already be modified by a prior :replace trigger.
    case fun.(captures, seg) do
      new_text when is_binary(new_text) ->
        %{seg | raw_text: new_text, stripped_text: new_text}

      other ->
        # Phase 05.3 D-18 (WR-05) — non-binary returns from {:replace, fn}
        # closures fall through to the unchanged segment. Without a log,
        # authors debugging "my replace trigger isn't firing" had no signal.
        # Mirrors Chain.run's non-Segment-return warning (chain.ex:75-80).
        Logger.warning(
          "Eclipse.Middleware.TriggerDispatcher: :replace closure for " <>
            "#{inspect(id)} returned non-binary #{inspect(other)} — segment unchanged"
        )

        seg
    end
  end

  defp apply_effect(
         %Eclipse.Trigger{effect: :conditional, notify: pid, id: id, source: source},
         seg,
         captures
       )
       when is_pid(pid) do
    case GenServer.call(
           pid,
           {:resolve_conditional, id, captures, seg},
           @conditional_timeout
         ) do
      {effect, _new_state} when effect in [:none, :gag] ->
        apply_effect(wrap_resolved_effect(id, source, pid, effect), seg, captures)

      {{:replace, _} = effect, _new_state} ->
        # WR-04: notification is intentionally suppressed here. The
        # `unless t.effect == :conditional` guard in process/2 (D-01) skips
        # notify for the top-level :conditional trigger, and the synthetic
        # trigger passed here carries notify: nil. Plugin authors who register
        # a :conditional trigger with notify: self() do NOT receive a
        # {:trigger_match, ...} message when the resolver returns {:replace, fun}.
        # This is by design: :conditional resolvers run synchronously inside the
        # GenServer.call (the resolver IS the notification — it receives the
        # segment directly via {:resolve_conditional, ...}). Async :trigger_match
        # notification would be double-dispatch and redundant for conditional.
        # See moduledoc "Conditional resolver" section for the rationale.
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

  defp apply_effect(%Eclipse.Trigger{effect: :conditional, id: id}, seg, _captures) do
    # Conditional with no notify pid — degenerate misconfiguration. The
    # earlier clause requires `is_pid(notify)`; this fallback only fires when
    # an imperative `Eclipse.Triggers.register/1` registered a :conditional
    # trigger with `notify: nil`. There is no resolver to call, so the
    # trigger can never produce an effect. Log so the misconfiguration is
    # visible; fail open per D-22.
    #
    # The declarative `@trigger` macro path always sets `notify: self()`
    # (D-14), so this clause is unreachable from declarative use. Reachable
    # only via the imperative API — the place plugin authors are most likely
    # to make this mistake.
    Logger.warning(
      "Eclipse.Middleware.TriggerDispatcher: :conditional trigger #{inspect(id)} " <>
        "registered without a notify pid — cannot resolve, segment unchanged (D-22). " <>
        "Imperative Eclipse.Triggers.register/1 must supply notify: pid for :conditional effects."
    )

    seg
  end

  # Wrap a conditional resolver's returned effect (:gag | {:replace, fn}) into
  # a synthesised %Eclipse.Trigger{} so apply_effect/3 can pattern-match on the
  # effect tag and dispatch through the same code path used for non-conditional
  # triggers — no duplicated effect-application logic. Called only from the
  # :conditional resolver flow above.
  #
  # The struct's pattern field is required by @enforce_keys; we use an empty
  # binary for :gmcp and an empty regex for line/prompt. The pattern is not
  # consulted during apply_effect/3, only the effect.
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
  defp notify(%Eclipse.Trigger{notify: nil}, _captures, _seg), do: :ok

  defp notify(%Eclipse.Trigger{notify: pid, id: id}, captures, seg) when is_pid(pid) do
    send(pid, {:trigger_match, id, captures, seg})
    :ok
  end
end
