defmodule Eclipse.BT.Loop do
  @moduledoc """
  Framework-shipped BT combat loop plain GenServer supervised directly by
  `Eclipse.Application`. It owns two ETS registries:

    * `:eclipse_bt_segments` — keyed by owner pid, stores `{pid, tree, priority,
      queue_types, inserted_at}`. Route plugin authors call `register_segment/2`
      from their `eclipse_init/1` to contribute a combat behavior sub-tree.

    * `:eclipse_bt_state_providers` — keyed by `owner_pid` (`:set` semantics),
      stores `{pid, domain, module}`. A single owner process can provide at most
      one domain; a second call from the same pid overwrites the first row. State
      provider plugins call `register_state_provider/1` from their `eclipse_init/1`.

  ## Cached composed tree

  The composed `%Eclipse.BT.Selector{}` of all registered segments is cached in
  GenServer state as `:composed_tree`. It is rebuilt ONLY when the segment
  registry changes — on `register_segment/2` calls or owner `:DOWN` messages.
  The on-prompt tick path reads the cached tree; it never re-sorts or re-composes.

  ## Prompt-driven tick

  On each `:eclipse_prompt` event the Loop:

    1. Reads the cached composed tree (nil = dormant, no-op when no segments registered).
    2. Aggregates claimed queue types across all segment rows.
    3. Clears READY entries for each claimed queue type before the tick.
    4. Builds the `%Eclipse.BT.Model{}` via registered StateProviders (each
       provider wrapped in `try/rescue` — one failing provider is skipped with a
       warning and never aborts assembly).
    5. Ticks `Eclipse.BT.Engine.tick/3` with `controller.plan = []` reset (prevents
       command accumulation across prompts).
    6. Dispatches the resulting plan to `CommandQueue.append/2` per entry.
    7. Stores the updated controller back with `plan: []`; hints/tags persist.

  ## CommandQueue resilience

  CommandQueue is a sibling under `:one_for_one`. A single liveness check gates
  the entire prompt tick: if CommandQueue is absent the Loop logs one warning and
  skips the tick. If CommandQueue crashes between the check and the dispatch calls,
  the casts are silently dropped (OTP fire-and-forget semantics). The next prompt
  retries naturally.

  ## Runtime overrides

  Write API (async casts): `set_hint/2`, `pause/0`, `resume/0`.
  Read API (sync calls): `get_hints/0`, `paused?/0`.
  Route predicates may call the read API to branch on current Loop state.

  Client GMCP `Eclipse.BT.SetHint` / `Eclipse.BT.Pause` /
  `Eclipse.BT.Resume` are intercepted via `Eclipse.Triggers.register/1` in
  `handle_continue(:setup, ...)`. GMCP-sourced strings are kept as raw binaries
  — never atomized (atom-table safety).

  ## Pause semantics

  `pause/0` sets `paused: true` AND immediately clears READY for all claimed
  queue types. `resume/0` restores ticking only; it does not re-queue the
  cleared commands.

  ## Atom-table safety

  No call to `String.to_atom/1` on any external input exists in this module.
  Hint keys from GMCP are kept as binaries.
  """

  use GenServer

  require Logger

  alias Eclipse.BT.{Controller, Engine, Model, Selector}
  alias Eclipse.{Events, Trigger, Triggers}
  alias Eclipse.Plugins.CommandQueue

  # ---------------------------------------------------------------------------
  # Public API — start_link / child_spec
  # ---------------------------------------------------------------------------

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  # ---------------------------------------------------------------------------
  # Public API — segment and state provider registration
  # ---------------------------------------------------------------------------

  @doc """
  Register a behavior tree segment for the given owner process.

  `tree` is any BT node struct (typically a `%Eclipse.BT.Selector{}` or
  `%Eclipse.BT.Sequence{}`). `opts` may include:

    * `:priority` — integer, higher = evaluated first (default 0).
    * `:queue_types` — list of queue type atoms claimed by this segment's
      actions. On each prompt the Loop clears READY for claimed types.

  The call blocks until the Loop has written the ETS row and rebuilt the
  cached composed tree, so registration is visible to the very next prompt.
  Monitors the calling process; on `:DOWN` the row is cleaned up automatically
  and the tree is rebuilt.
  """
  @spec register_segment(term(), keyword()) :: :ok
  def register_segment(tree, opts \\ []) do
    GenServer.call(__MODULE__, {:register_segment, tree, opts})
  end

  @doc """
  Register a `Eclipse.BT.StateProvider` module for model assembly.

  `module` must implement the `Eclipse.BT.StateProvider` behaviour (defining
  `domain/0` and `build/1`). The domain atom is read from `module.domain/0`.

  The call blocks until the row is written to ETS. Monitors the calling
  process; on `:DOWN` the row is cleaned up automatically.

  The 2-arity form additionally creates a named ETS table for the provider and
  inserts an initial row. The table is created in the calling process (the
  provider plugin's GenServer) so ownership and lifetime are tied to that process.

  Options:
    - `:ets_table` — atom name for the new named ETS table (required)
    - `:initial` — initial `{key, value}` tuple inserted after table creation (required)
  """
  @spec register_state_provider(module(), keyword()) :: :ok
  def register_state_provider(module, opts) do
    ets_table = Keyword.fetch!(opts, :ets_table)
    initial = Keyword.fetch!(opts, :initial)
    :ets.new(ets_table, [:named_table, :public, :set, {:read_concurrency, true}])
    :ets.insert(ets_table, initial)
    register_state_provider(module)
  end

  @spec register_state_provider(module()) :: :ok
  def register_state_provider(module) do
    GenServer.call(__MODULE__, {:register_state_provider, module})
  end

  # ---------------------------------------------------------------------------
  # Public API — override write API (casts)
  # ---------------------------------------------------------------------------

  @doc """
  Set a hint value in the controller hint map. Both key and value persist
  across ticks. Keys from GMCP input MUST be passed as binaries — never
  atomized at runtime (atom-table safety).
  """
  @spec set_hint(binary() | atom(), term()) :: :ok
  def set_hint(key, value) do
    GenServer.cast(__MODULE__, {:set_hint, key, value})
  end

  @doc """
  Pause the combat loop. Sets paused: true AND immediately clears READY
  for all claimed queue types. No tick fires until `resume/0`.
  """
  @spec pause() :: :ok
  def pause do
    GenServer.cast(__MODULE__, :pause)
  end

  @doc """
  Resume the combat loop after a pause. Ticking resumes on the next
  `:eclipse_prompt`. Does not re-queue commands cleared during pause.
  """
  @spec resume() :: :ok
  def resume do
    GenServer.cast(__MODULE__, :resume)
  end

  # ---------------------------------------------------------------------------
  # Public API — read API (sync calls)
  # ---------------------------------------------------------------------------

  @doc """
  Return the current hint map from the controller.
  """
  @spec get_hints() :: map()
  def get_hints do
    GenServer.call(__MODULE__, :get_hints)
  end

  @doc """
  Return whether the loop is currently paused.
  """
  @spec paused?() :: boolean()
  def paused? do
    GenServer.call(__MODULE__, :paused?)
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks — init / handle_continue
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init(_opts) do
    state = %{
      conn_pid: nil,
      controller: %Controller{},
      paused: false,
      monitors: %{},
      composed_tree: nil
    }

    {:ok, state, {:continue, :setup}}
  end

  @impl GenServer
  def handle_continue(:setup, state) do
    pm = Process.whereis(Eclipse.PluginManager)
    base_opts = [:named_table, :public, :set, {:read_concurrency, true}]

    ets_opts =
      case pm do
        nil -> base_opts
        pid when is_pid(pid) -> [{:heir, pid, nil} | base_opts]
      end

    drop_old_then_create(:eclipse_bt_segments, ets_opts, pm)
    drop_old_then_create(:eclipse_bt_state_providers, ets_opts, pm)

    Events.subscribe(:eclipse_prompt)
    Events.subscribe(:eclipse_connection_up)
    Events.subscribe(:eclipse_connection_down)
    Events.subscribe(:eclipse_plugin_reloaded)

    # Register 3 client-direction GMCP intercept triggers.
    # These are volatile on TriggerDispatcher restart — re-registered in
    # handle_info({:eclipse_event, :eclipse_plugin_reloaded, ...}).
    register_gmcp_triggers()

    {:noreply, state}
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks — handle_call (registration + read API)
  # ---------------------------------------------------------------------------

  @impl GenServer
  def handle_call({:register_segment, tree, opts}, {from_pid, _}, state) do
    # Monitor once per pid — if already monitored (e.g., this pid also registered
    # a state provider), reuse the existing ref to avoid a double-cleanup on :DOWN.
    {ref, new_monitors} =
      case Map.get(state.monitors, from_pid) do
        nil ->
          r = Process.monitor(from_pid)
          {r, Map.put(state.monitors, from_pid, r)}

        existing_ref ->
          {existing_ref, state.monitors}
      end

    _ = ref
    priority = Keyword.get(opts, :priority, 0)
    queue_types = Keyword.get(opts, :queue_types, [])
    inserted_at = System.monotonic_time()

    :ets.insert(:eclipse_bt_segments, {from_pid, tree, priority, queue_types, inserted_at})
    new_tree = rebuild_tree()

    {:reply, :ok, %{state | monitors: new_monitors, composed_tree: new_tree}}
  end

  def handle_call({:register_state_provider, module}, {from_pid, _}, state) do
    # Monitor once per pid — if already monitored (e.g., this pid also registered
    # a segment), reuse the existing ref to avoid a double-cleanup on :DOWN.
    {ref, new_monitors} =
      case Map.get(state.monitors, from_pid) do
        nil ->
          r = Process.monitor(from_pid)
          {r, Map.put(state.monitors, from_pid, r)}

        existing_ref ->
          {existing_ref, state.monitors}
      end

    _ = ref
    domain = module.domain()
    :ets.insert(:eclipse_bt_state_providers, {from_pid, domain, module})

    {:reply, :ok, %{state | monitors: new_monitors}}
  end

  def handle_call(:get_hints, _from, state) do
    {:reply, state.controller.hints, state}
  end

  def handle_call(:paused?, _from, state) do
    {:reply, state.paused, state}
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks — handle_cast (override write API)
  # ---------------------------------------------------------------------------

  @impl GenServer
  def handle_cast({:set_hint, key, value}, state) do
    new_hints = Map.put(state.controller.hints, key, value)
    new_ctrl = %{state.controller | hints: new_hints}
    {:noreply, %{state | controller: new_ctrl}}
  end

  def handle_cast(:pause, state) do
    Logger.info("BT.Loop: paused")
    # Immediately clear READY for all claimed queue types on pause
    claimed = aggregate_claimed_qtypes()
    clear_queues_if_alive(claimed)
    {:noreply, %{state | paused: true}}
  end

  def handle_cast(:resume, state) do
    Logger.info("BT.Loop: resumed")
    {:noreply, %{state | paused: false}}
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks — handle_info
  # ---------------------------------------------------------------------------

  @impl GenServer
  # Owner process died — clean up its ETS rows and rebuild the cached tree.
  # monitors is keyed by pid → ref; a single :DOWN fires once per monitored pid.
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    if Map.get(state.monitors, pid) == ref do
      :ets.delete(:eclipse_bt_segments, pid)
      :ets.match_delete(:eclipse_bt_state_providers, {pid, :_, :_})
      new_tree = rebuild_tree()
      new_monitors = Map.delete(state.monitors, pid)
      {:noreply, %{state | monitors: new_monitors, composed_tree: new_tree}}
    else
      {:noreply, state}
    end
  end

  # Connection up — capture conn_pid so we can pass it to StateProviders.
  def handle_info({:eclipse_event, :eclipse_connection_up, %{conn_pid: pid}}, state) do
    {:noreply, %{state | conn_pid: pid}}
  end

  # Connection down — clear conn_pid so the dormant guard fires on the next prompt.
  def handle_info({:eclipse_event, :eclipse_connection_down, _payload}, state) do
    {:noreply, %{state | conn_pid: nil}}
  end

  # TriggerDispatcher reloaded — re-register the 3 GMCP intercept triggers
  # Imperative triggers are volatile on TriggerDispatcher restart.
  def handle_info(
        {:eclipse_event, :eclipse_plugin_reloaded,
         %{module: Eclipse.Middleware.TriggerDispatcher}},
        state
      ) do
    register_gmcp_triggers()
    {:noreply, state}
  end

  # Prompt — dormant when conn_pid is nil (connection not yet established).
  def handle_info({:eclipse_event, :eclipse_prompt, _}, %{conn_pid: nil} = state) do
    {:noreply, state}
  end

  # Prompt — dormant when paused.
  def handle_info({:eclipse_event, :eclipse_prompt, _}, %{paused: true} = state) do
    {:noreply, state}
  end

  # Prompt — dormant when no segments are registered (cached tree is nil).
  def handle_info({:eclipse_event, :eclipse_prompt, _}, %{composed_tree: nil} = state) do
    {:noreply, state}
  end

  # Prompt — tick with the cached composed tree.
  def handle_info({:eclipse_event, :eclipse_prompt, _payload}, state) do
    Logger.debug("BT.Loop: prompt tick start (conn_pid=#{inspect(state.conn_pid)})")

    # Guard CommandQueue liveness before clearing + dispatching (resilience).
    # Returns {:alive, pid} or :down.
    case check_command_queue_alive() do
      :down ->
        Logger.warning("BT.Loop: CommandQueue is down — skipping tick, will retry next prompt")
        {:noreply, state}

      {:alive, cq_pid} ->
        # 1. Aggregate claimed queue types across all registered segments.
        claimed = aggregate_claimed_qtypes()

        # 2. Clear READY entries for all claimed types.
        Logger.debug("BT.Loop: clearing READY for qtypes #{inspect(claimed)}")
        Enum.each(claimed, fn qtype -> GenServer.cast(cq_pid, {:clear, qtype}) end)

        # 3. Build model with per-provider error isolation.
        providers = :ets.tab2list(:eclipse_bt_state_providers)
        model = build_model(providers, state.conn_pid)

        # 4. Tick with the CACHED composed tree (no recomposition per tick).
        tick_ctrl = %{state.controller | plan: []}
        {_status, updated_ctrl} = Engine.tick(state.composed_tree, model, tick_ctrl)

        # 5. Dispatch plan to CommandQueue via pid (not module atom — atom is unregistered).
        Logger.info(
          "BT.Loop: tick complete — dispatching #{length(updated_ctrl.plan)} plan entries"
        )

        Enum.each(updated_ctrl.plan, fn {qtype, commands} ->
          GenServer.cast(cq_pid, {:append, qtype, commands, []})
        end)

        # 6. Store controller with plan reset; hints/tags persist.
        new_ctrl = %{updated_ctrl | plan: []}
        {:noreply, %{state | controller: new_ctrl}}
    end
  end

  # GMCP intercept: Eclipse.BT.SetHint — gag + update hint.
  # Hint key kept as binary — never atomized from GMCP input (atom-table safety).
  def handle_info({:trigger_match, :bt_set_hint, _ctx, seg, _conn_pid}, state) do
    body = seg.body || %{}
    key = Map.get(body, "key")
    value = Map.get(body, "value")
    Logger.info("BT.Loop: GMCP SetHint #{inspect(key)} → #{inspect(value)}")
    new_hints = Map.put(state.controller.hints, key, value)
    new_ctrl = %{state.controller | hints: new_hints}
    {:noreply, %{state | controller: new_ctrl}}
  end

  # GMCP intercept: Eclipse.BT.Pause
  def handle_info({:trigger_match, :bt_pause, _ctx, _seg, _conn_pid}, state) do
    Logger.info("BT.Loop: GMCP Pause received")
    claimed = aggregate_claimed_qtypes()
    clear_queues_if_alive(claimed)
    {:noreply, %{state | paused: true}}
  end

  # GMCP intercept: Eclipse.BT.Resume
  def handle_info({:trigger_match, :bt_resume, _ctx, _seg, _conn_pid}, state) do
    Logger.info("BT.Loop: GMCP Resume received")
    {:noreply, %{state | paused: false}}
  end

  # Catch-all for unhandled eclipse events (e.g., other plugin lifecycle events).
  def handle_info({:eclipse_event, _topic, _payload}, state) do
    {:noreply, state}
  end

  # ---------------------------------------------------------------------------
  # Private — tree composition
  # ---------------------------------------------------------------------------

  # Read segment rows from ETS, sort by priority DESC then inserted_at ASC
  # (tie-breaking by insertion order for deterministic composition).
  defp read_segments_sorted do
    :eclipse_bt_segments
    |> :ets.tab2list()
    |> Enum.sort_by(fn {_pid, _tree, priority, _qtypes, inserted_at} ->
      {-priority, inserted_at}
    end)
  end

  # Build the composed Selector from sorted segment rows.
  # Returns nil when no segments are registered (dormant state).
  defp compose_tree([]), do: nil

  defp compose_tree(segments) do
    children = Enum.map(segments, fn {_pid, tree, _priority, _qtypes, _inserted_at} -> tree end)
    %Selector{children: children}
  end

  # Rebuild the cached tree from current ETS state.
  # Called on register_segment and :DOWN events only — never on the prompt path.
  defp rebuild_tree do
    read_segments_sorted() |> compose_tree()
  end

  # Aggregate claimed queue types across all currently registered segments.
  # Enum.uniq/1 deduplicates overlapping claims so CommandQueue.clear is called
  # at most once per queue type per tick.
  defp aggregate_claimed_qtypes do
    :eclipse_bt_segments
    |> :ets.tab2list()
    |> Enum.flat_map(fn {_pid, _tree, _priority, qtypes, _inserted_at} -> qtypes end)
    |> Enum.uniq()
  end

  # ---------------------------------------------------------------------------
  # Private — model assembly with per-provider error isolation
  # ---------------------------------------------------------------------------

  # Reduces provider rows into %Model{} via Map.put/3. Each provider call is
  # wrapped in try/rescue — a raising provider is skipped (domain absent) with
  # a single Logger.warning/1 and never aborts model assembly.
  defp build_model(providers, conn_pid) do
    Enum.reduce(providers, %Model{}, fn {_pid, domain, module}, acc ->
      try do
        value = module.build(conn_pid)
        Map.put(acc, domain, value)
      rescue
        err ->
          Logger.warning(
            "BT.Loop: StateProvider #{inspect(module)} raised during build/1 — skipping domain #{inspect(domain)}: #{inspect(err)}"
          )

          acc
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Private — CommandQueue resilience
  # ---------------------------------------------------------------------------

  defp check_command_queue_alive do
    case Registry.lookup(Eclipse.PluginRegistry, CommandQueue) do
      [{pid, _}] -> {:alive, pid}
      [] -> :down
    end
  end

  defp clear_queues_if_alive(qtypes) do
    case check_command_queue_alive() do
      {:alive, pid} -> Enum.each(qtypes, fn qtype -> GenServer.cast(pid, {:clear, qtype}) end)
      :down -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Private — GMCP trigger registration
  # ---------------------------------------------------------------------------

  # Registers the 3 client-direction GMCP intercept triggers imperatively.
  # These are volatile on TriggerDispatcher restart; re-called from
  # handle_info({:eclipse_event, :eclipse_plugin_reloaded, ...}).
  # Effect :gag suppresses the command from reaching the server; notify: self()
  # delivers {:trigger_match, id, ctx, seg, conn_pid} into this process's mailbox.
  defp register_gmcp_triggers do
    self_pid = self()

    Triggers.register(%Trigger{
      owner: self_pid,
      id: :bt_set_hint,
      source: :gmcp,
      direction: :client,
      pattern: "Eclipse.BT.SetHint",
      effect: :gag,
      notify: self_pid
    })

    Triggers.register(%Trigger{
      owner: self_pid,
      id: :bt_pause,
      source: :gmcp,
      direction: :client,
      pattern: "Eclipse.BT.Pause",
      effect: :gag,
      notify: self_pid
    })

    Triggers.register(%Trigger{
      owner: self_pid,
      id: :bt_resume,
      source: :gmcp,
      direction: :client,
      pattern: "Eclipse.BT.Resume",
      effect: :gag,
      notify: self_pid
    })
  end

  # ---------------------------------------------------------------------------
  # Private — ETS table lifecycle (copied from TriggerDispatcher)
  # ---------------------------------------------------------------------------

  defp drop_old_then_create(name, opts, pm) do
    case :ets.whereis(name) do
      :undefined ->
        :ets.new(name, opts)

      _existing when is_pid(pm) ->
        :ok = GenServer.call(pm, {:drop_inherited_table, name})
        :ets.new(name, opts)

      _existing ->
        try do
          :ets.delete(name)
        rescue
          ArgumentError -> :ok
        end

        :ets.new(name, opts)
    end
  end
end
