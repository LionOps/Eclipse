defmodule Eclipse.PluginManager do
  @moduledoc """
  GenServer that owns plugin lifecycle state, implements dependency-ordered loading
  via :digraph/:digraph_utils, and broadcasts middleware-chain rebuilds via the
  `Eclipse.PluginRegistry` PubSub key `:middleware_chain_changed`.

  PluginManager monitors each plugin process it starts so its state stays in sync
  with actual process state when plugins crash or exceed restart limits.

  ## State shape

      %{
        plugins: %{module => %{status: :running | :stopped | :crashed, opts: keyword()}},
        monitors: %{reference => module},  # reverse map: monitor ref -> module atom
        dispatcher_monitor: reference() | nil,  # monitor ref for Eclipse.Middleware.TriggerDispatcher (D-06)
        dispatcher_retries: non_neg_integer()  # retry counter for :check_dispatcher poll loop (CR-02)
      }

  Phase 5/5.1 cached per-direction tier lists in PluginManager state; Phase 5.2
  Plan 06 removed that cache. The middleware chain is now computed on-demand
  via `middleware_chain/1` (Plan 06, D-20) and ConnectionHandlers cache it
  locally per connection. Chain rebuilds are broadcast via `Registry.dispatch/3`
  on `Eclipse.PluginRegistry` key `:middleware_chain_changed` so every cached
  subscriber refreshes on the next message.

  ## Plugin status lifecycle

  - `:running` — process is alive and registered in PluginRegistry
  - `:stopped` — cleanly stopped via stop/1 (process exited :normal)
  - `:crashed` — process exited abnormally (or exceeded max_restarts)

  When DynamicSupervisor exhausts max_restarts, the plugin process stays :crashed
  in PluginManager state — signaling to operators that manual intervention is needed.

  ## Removed APIs (Phase 5.2 Plan 06 — Req. 1, Req. 2, D-05, D-06, D-17)

  The following pipeline-era + lifecycle surface was removed:

    * Connection lifecycle notify hooks (D-05/D-06 — deferred to Phase 7
      PubSub lifecycle redesign)
    * Client-command dispatch + the historical text-prefix proxy command path
      (Req. 2, SEED-001 — replaced by an outbound-GMCP command surface in
      Phase 6 STR-07)
    * Standalone GMCP dispatch (D-17 — GMCP unifies into the Segment flow
      through the middleware chain via `Eclipse.Middleware.TriggerDispatcher`)
    * Per-direction sorted plugin lists (replaced by `middleware_chain/1` +
      `broadcast_chain_changed/1`)
  """

  use GenServer
  require Logger

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Start PluginManager as a named process.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Load a list of plugin modules. Performs topological sort based on declared
  deps, then starts them in order.

  Returns `:ok` on full success.
  Returns `{:error, {:missing_dep, module, dep}}` if a dep is missing from the
  load list — independent plugins in the same call still start.
  Returns `{:error, {:circular_deps, cycles}}` if circular deps detected — nothing starts.

  Loading is non-atomic: if a dependency cluster fails, independent plugins in the
  same call still start. Callers that require all-or-nothing semantics must check
  the return value and stop any started plugins manually.
  """
  def load(modules) when is_list(modules) do
    GenServer.call(__MODULE__, {:load, modules})
  end

  @doc """
  Start a previously loaded (but stopped) plugin by module name.
  Returns `{:error, :not_loaded}` if the plugin was never loaded.
  """
  def start(module) do
    GenServer.call(__MODULE__, {:start, module})
  end

  @doc """
  Stop a running plugin cleanly without triggering a restart.
  Uses DynamicSupervisor.terminate_child which sends :shutdown, triggering
  :transient restart semantics (no restart on :normal/:shutdown exit).
  """
  def stop(module) do
    GenServer.call(__MODULE__, {:stop, module})
  end

  @doc """
  Stop a plugin and remove it from the plugins map entirely.
  """
  def unload(module) do
    GenServer.call(__MODULE__, {:unload, module})
  end

  @doc """
  Return the current status map of all loaded plugins.
  """
  def list do
    GenServer.call(__MODULE__, :list)
  end

  @doc """
  Return the middleware chain for the requested direction as a list of
  `{module, ets_table_or_nil}` tuples sorted by `__eclipse_middleware__().priority`
  (ascending — lower runs first).

  Per CONTEXT.md D-07: middleware modules expose `__eclipse_middleware__/0`
  metadata and (optionally) `__eclipse_table__/0`. Reactive plugins
  (those that don't `use Eclipse.Middleware`) are NOT included — they receive
  trigger matches via `send/2` from `Eclipse.Middleware.TriggerDispatcher`,
  not by sitting in the chain.

  REVIEW REVISION (Plan 03 + Plan 05 cross-plan composition): every module that
  uses `use Eclipse.Middleware` has `__eclipse_table__/0` (default `nil`,
  defoverridable). Middleware that own ETS (e.g. `Eclipse.Middleware.TriggerDispatcher`)
  override and return their table atom; middleware that don't (e.g. a future
  Logger middleware) inherit `nil`. The `middleware_table/1` helper handles
  both cases — `nil` is passed through to `process(seg, nil)`; an atom is
  resolved via `:ets.whereis/1` and returned as the atom (or `nil` if the
  table doesn't yet exist).

  Phase 5.2 (D-20). Called from `Eclipse.ConnectionHandler.init/1` once per
  direction per connection; the result is cached in handler state and refreshed
  on `{:chain_changed, _direction}` PubSub messages.
  """
  @spec middleware_chain(:server | :client) :: [{module(), :ets.tid() | atom() | nil}]
  def middleware_chain(direction) when direction in [:server, :client] do
    GenServer.call(__MODULE__, {:middleware_chain, direction})
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init(_opts) do
    # Phase 05.3 D-05 (WR-02) — rediscover live plugins from Eclipse.PluginRegistry.
    #
    # Eclipse.PluginManager runs under :one_for_one supervision; if it crashes
    # and restarts, the plugin processes under Eclipse.PluginSupervisor stay
    # alive but PluginManager would otherwise wake up with empty state. That
    # leaves middleware_chain/1 returning a stale (or empty) chain, which
    # ConnectionHandlers cache forever. Rediscover from the Registry so post-
    # crash recovery preserves the chain.
    #
    # Eclipse.PluginRegistry is a :duplicate Registry (plugin.ex:241) but we
    # only register one entry per module from plugin init/1, so the result is
    # de-facto unique. Match-spec returns [{module, pid}, ...].
    # Phase 05.3 CR-02 fix — :dispatcher_retries belongs in the documented
    # state shape. Adding it here ensures every handle_* callback receives a
    # state map with a known contract; the Map.get/3 default in
    # handle_info(:check_dispatcher, _) is replaced with direct field access.
    initial_state = %{plugins: %{}, monitors: %{}, dispatcher_monitor: nil, dispatcher_retries: 0}

    state =
      case Process.whereis(Eclipse.PluginRegistry) do
        nil ->
          # Bootstrap path (Application start order, or test env without registry).
          # Tests that don't run under the full supervision tree never hit the
          # rediscovery branch — that's correct: no plugins exist yet.
          initial_state

        _registry ->
          Eclipse.PluginRegistry
          |> Registry.select([{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
          |> Enum.reduce(initial_state, fn {module, pid}, acc ->
            if is_pid(pid) and Process.alive?(pid) do
              ref = Process.monitor(pid)

              # NOTE (IN-04 known limitation): opts are not preserved across
              # PluginManager restart. PluginRegistry stores the module atom,
              # not the opts, so re-adopted plugins receive opts: [] here.
              # If stop/1 + start/1 is later called, the caller must re-supply
              # opts explicitly. In production, load/2 always provides opts at
              # startup; crash-recovery opts-loss is an accepted trade-off.
              %{
                acc
                | plugins: Map.put(acc.plugins, module, %{status: :running, opts: []}),
                  monitors: Map.put(acc.monitors, ref, module)
              }
            else
              acc
            end
          end)
      end

    # Phase 05.3 D-06 (WR-03) — monitor Eclipse.Middleware.TriggerDispatcher.
    #
    # The dispatcher is supervised under Eclipse.Application directly (not
    # via PluginSupervisor), so PluginManager doesn't see it through the
    # plugin lifecycle. Monitor it explicitly: on :DOWN we broadcast a chain-
    # changed event so ConnectionHandlers refresh their cached chains. On
    # post-restart re-emergence (handled in handle_info(:check_dispatcher, _))
    # we re-monitor and broadcast again — D-07 mandates BOTH broadcasts.
    state = monitor_trigger_dispatcher(state)

    # Re-broadcast :chain_changed for both directions if we rediscovered any
    # plugins. ConnectionHandlers register under :middleware_chain_changed in
    # their own init/1 — if PluginManager came up AFTER ConnectionHandlers
    # (PluginManager crash mid-flight), the handlers' caches are stale and
    # need a kick.
    if map_size(state.plugins) > 0 do
      broadcast_chain_changed(:server)
      broadcast_chain_changed(:client)
    end

    {:ok, state}
  end

  # D-06 helper — Process.whereis + Process.monitor for the singleton dispatcher.
  # Returns the state with state.dispatcher_monitor set (or nil if the dispatcher
  # is not yet alive). Tolerates the bootstrap window where Eclipse.Application
  # is still starting children: a :check_dispatcher message is scheduled to retry.
  defp monitor_trigger_dispatcher(state) do
    case Process.whereis(Eclipse.Middleware.TriggerDispatcher) do
      nil ->
        # Dispatcher not yet started OR restart-loop exhausted. Schedule a
        # short retry; if the dispatcher comes up later we'll re-monitor.
        Process.send_after(self(), :check_dispatcher, 50)
        %{state | dispatcher_monitor: nil}

      pid when is_pid(pid) ->
        ref = Process.monitor(pid)
        %{state | dispatcher_monitor: ref}
    end
  end

  @impl GenServer
  def handle_call({:load, modules}, _from, state) do
    # Normalize input: each element may be a plain module atom OR a {module, opts} tuple.
    # opts are preserved through the topological sort and passed to start_modules_in_order.
    normalized =
      Enum.map(modules, fn
        {mod, opts} when is_atom(mod) and is_list(opts) -> {mod, opts}
        mod when is_atom(mod) -> {mod, []}
      end)

    # opts_map: module => opts — used to re-attach opts after topsort reorders modules
    opts_map = Map.new(normalized, fn {mod, opts} -> {mod, opts} end)

    # Build plugin specs: [{module, [dep_module, ...]}] for dependency resolution
    plugin_specs =
      Enum.map(normalized, fn {mod, _opts} ->
        deps = mod.__eclipse_deps__()
        {mod, deps}
      end)

    case build_load_order(plugin_specs) do
      {:error, {:missing_dep, failing_mod, missing_dep}} ->
        # Compute the cluster of modules that transitively depend on the missing dep.
        # The failing cluster = modules that cannot be started.
        # Independent modules (not in failing cluster) CAN still start.
        failing_cluster = compute_failing_cluster(plugin_specs, failing_mod)

        independent_specs =
          Enum.reject(plugin_specs, fn {mod, _deps} -> mod in failing_cluster end)
          |> Enum.map(fn {mod, _deps} -> {mod, Map.get(opts_map, mod, [])} end)

        {new_state, started} = start_modules_in_order(independent_specs, state)
        broadcast_chain_changed_for_modules(started)

        Logger.warning(
          "Eclipse.PluginManager: cannot load #{inspect(failing_mod)} — " <>
            "missing dep #{inspect(missing_dep)}. " <>
            "Failed cluster: #{inspect(failing_cluster)}. " <>
            "Independent plugins started: #{Enum.map(independent_specs, &elem(&1, 0)) |> inspect()}"
        )

        {:reply, {:error, {:missing_dep, failing_mod, missing_dep}}, new_state}

      {:error, {:circular_deps, cycles}} ->
        Logger.warning(
          "Eclipse.PluginManager: circular dependency detected in load request. " <>
            "Cycles: #{inspect(cycles)}. Nothing was started."
        )

        {:reply, {:error, {:circular_deps, cycles}}, state}

      {:ok, order} ->
        # Re-attach opts preserved from input; topsort returns plain module atoms
        ordered_specs = Enum.map(order, fn mod -> {mod, Map.get(opts_map, mod, [])} end)
        {new_state, started} = start_modules_in_order(ordered_specs, state)
        broadcast_chain_changed_for_modules(started)
        {:reply, :ok, new_state}
    end
  end

  @impl GenServer
  def handle_call({:start, module}, _from, state) do
    case Map.get(state.plugins, module) do
      nil ->
        {:reply, {:error, :not_loaded}, state}

      entry ->
        opts = Map.get(entry, :opts, [])

        case Eclipse.PluginSupervisor.start_plugin(module, opts) do
          {:ok, pid} ->
            ref = Process.monitor(pid)
            new_monitors = Map.put(state.monitors, ref, module)
            new_plugins = Map.put(state.plugins, module, %{status: :running, opts: opts})
            new_state = %{state | plugins: new_plugins, monitors: new_monitors}
            broadcast_chain_changed_for(module)
            {:reply, :ok, new_state}

          {:error, reason} ->
            Logger.warning(
              "Eclipse.PluginManager: failed to start #{inspect(module)} — #{inspect(reason)}"
            )

            {:reply, {:error, reason}, state}
        end
    end
  end

  @impl GenServer
  def handle_call({:stop, module}, _from, state) do
    case Map.get(state.plugins, module) do
      nil ->
        {:reply, {:error, :not_loaded}, state}

      _entry ->
        Eclipse.PluginSupervisor.stop_plugin(module)

        # WR-01 fix: proactively remove the monitor ref so the incoming
        # :DOWN (reason=:shutdown) does not fire a second broadcast_chain_changed.
        # Without this, the :DOWN handler at line ~435 re-processes the stop,
        # sets status :stopped again (idempotent), and fires a spurious
        # broadcast — doubling chain-rebuild PubSub traffic on every clean stop.
        # The ref stays valid until the process exits; demonitor is not needed
        # because the :DOWN will simply hit the {nil, _monitors} no-op branch.
        new_monitors =
          state.monitors
          |> Enum.reject(fn {_ref, mod} -> mod == module end)
          |> Map.new()

        new_plugins = Map.update!(state.plugins, module, &%{&1 | status: :stopped})
        broadcast_chain_changed_for(module)
        {:reply, :ok, %{state | plugins: new_plugins, monitors: new_monitors}}
    end
  end

  @impl GenServer
  def handle_call({:unload, module}, _from, state) do
    # stop_plugin returns :ok or {:error, :not_found} — both are fine here
    Eclipse.PluginSupervisor.stop_plugin(module)
    new_plugins = Map.delete(state.plugins, module)

    # Remove any monitor refs for this module so the :DOWN message (from stop_plugin)
    # does not re-insert the module back into plugins with :crashed status.
    new_monitors =
      state.monitors
      |> Enum.reject(fn {_ref, mod} -> mod == module end)
      |> Map.new()

    broadcast_chain_changed_for(module)
    {:reply, :ok, %{state | plugins: new_plugins, monitors: new_monitors}}
  end

  @impl GenServer
  def handle_call(:list, _from, state) do
    {:reply, state.plugins, state}
  end

  # Phase 05.3 D-08 (CR-03 sync heir coordination) — the dispatcher calls this
  # from its handle_continue(:create_tables, _) when restarting after a crash.
  # PluginManager IS the heir of the trigger tables (per
  # trigger_dispatcher.ex's [{:heir, pm, nil} | base] opts). The :"ETS-TRANSFER"
  # handler is ASYNCHRONOUS — the message lands in PluginManager's mailbox
  # when the dispatcher dies, but the new dispatcher's handle_continue may
  # run before that message is processed. This synchronous handle_call makes
  # ordering deterministic: the dispatcher waits for PluginManager to drop
  # the table before recreating it.
  #
  # The actual delete runs from PluginManager's process — which IS the table
  # owner via heir transfer — so :ets.delete is legal (whole-table delete
  # requires the calling process to be the owner of a public table).
  @impl GenServer
  def handle_call({:drop_inherited_table, name}, _from, state) when is_atom(name) do
    # Phase 6.2 ownership guard — see :ETS-TRANSFER handler comment. Even on
    # this synchronous path, the table may belong to a freshly-started plugin
    # (e.g. the caller raced with another start that already recreated it).
    # Only delete when PluginManager is the owner.
    self = self()

    case :ets.info(name, :owner) do
      :undefined ->
        # Already gone — the :"ETS-TRANSFER" message was already processed,
        # or the table was never created.
        :ok

      ^self ->
        # Owned by PluginManager (heir transfer); delete is legal.
        :ets.delete(name)

      _other ->
        # Owned by someone else (re-created by a different plugin). Leave it.
        :ok
    end

    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_call({:middleware_chain, direction}, _from, state) do
    chain =
      state.plugins
      |> Enum.filter(fn {_mod, entry} -> entry.status == :running end)
      |> Enum.map(fn {mod, _entry} -> mod end)
      |> Enum.filter(&middleware_for_direction?(&1, direction))
      |> Enum.sort_by(&middleware_priority/1)
      |> Enum.map(fn mod -> {mod, middleware_table(mod)} end)

    # Plan 05 supervises Eclipse.Middleware.TriggerDispatcher under
    # Eclipse.Application — it is NOT loaded via PluginManager. Inject it into
    # the server-direction chain at its declared priority so the chain runner
    # picks it up. The dispatcher's process/2 ignores its `table` argument and
    # reads all three source-bucket tables via Eclipse.Triggers.all_for_source/1.
    chain
    |> maybe_add_trigger_dispatcher(direction)
    |> Enum.sort_by(fn {mod, _table} -> middleware_priority(mod) end)
    |> then(&{:reply, &1, state})
  end

  # Phase 05.3 D-06 (WR-03) — dispatcher :DOWN branch.
  # Eclipse.Middleware.TriggerDispatcher is supervised under Eclipse.Application
  # and not via PluginSupervisor; we monitor it directly in init/1. On :DOWN we
  # broadcast :chain_changed for BOTH directions (D-07: NOT coalesced) so
  # ConnectionHandlers refresh and recompute the chain WITHOUT the dispatcher.
  # A :check_dispatcher message is scheduled so we re-monitor when the
  # supervisor restarts the dispatcher.
  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{dispatcher_monitor: ref} = state) do
    Logger.warning(
      "Eclipse.PluginManager: TriggerDispatcher went down — broadcasting :chain_changed " <>
        "for both directions (D-06 / WR-03)"
    )

    broadcast_chain_changed(:server)
    broadcast_chain_changed(:client)

    # Schedule a re-monitor attempt; the supervisor's :transient restart of the
    # dispatcher will replace its pid within milliseconds. The retry coalesces
    # against multiple :DOWN events for the same singleton (we only care about
    # the most recent dispatcher pid).
    Process.send_after(self(), :check_dispatcher, 50)

    {:noreply, %{state | dispatcher_monitor: nil}}
  end

  # Phase 05.3 D-03 (CR-02) — re-monitor a :transient-restarted plugin.
  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _monitors} ->
        # Unknown monitor ref — ignore (race with on_exit cleanup, etc.)
        {:noreply, state}

      {module, monitors_after_pop} ->
        # Phase 05.3 D-03 — check whether the supervisor has already restarted
        # the plugin with a new pid. PluginSupervisor.start_plugin/2 uses
        # :sys.get_state(pid) to wait for handle_continue+init to complete
        # before returning, so by the time we receive :DOWN the new pid is
        # already registered in Eclipse.PluginRegistry (D-04 trust ordering).
        case Registry.lookup(Eclipse.PluginRegistry, module) do
          [{new_pid, _value} | _] when is_pid(new_pid) ->
            # Supervisor restart succeeded — re-monitor the new pid; status
            # stays :running. Broadcast :chain_changed so ConnectionHandlers
            # refresh their cached chains and pick up the resurrected plugin.
            new_ref = Process.monitor(new_pid)
            new_monitors = Map.put(monitors_after_pop, new_ref, module)

            new_plugins =
              Map.update(state.plugins, module, %{status: :running, opts: []}, fn entry ->
                %{entry | status: :running}
              end)

            Logger.debug(
              "Eclipse.PluginManager: plugin #{inspect(module)} restarted by " <>
                "supervisor (#{inspect(reason)} → re-monitored)"
            )

            broadcast_chain_changed_for(module)
            {:noreply, %{state | plugins: new_plugins, monitors: new_monitors}}

          [] ->
            # No replacement visible yet. Two cases:
            #   1. The supervisor is restarting the plugin but the new pid has not
            #      yet called init/1 and registered in PluginRegistry (timing gap).
            #   2. The supervisor exhausted max_restarts, or the plugin stopped cleanly.
            #
            # For crashes (reason not in [:normal, :shutdown]), schedule a short
            # retry to distinguish case 1 from case 2 — the new pid registers
            # within a few milliseconds of the supervisor restart.
            # For clean exits, the plugin stopped intentionally; mark :stopped now.
            if reason in [:normal, :shutdown] do
              Logger.debug(
                "Eclipse.PluginManager: plugin #{inspect(module)} stopped (#{inspect(reason)})"
              )

              new_plugins =
                Map.update(state.plugins, module, %{status: :stopped, opts: []}, fn entry ->
                  %{entry | status: :stopped}
                end)

              broadcast_chain_changed_for(module)
              {:noreply, %{state | plugins: new_plugins, monitors: monitors_after_pop}}
            else
              # Crashed — check back shortly; the supervisor may be mid-restart.
              # Stash a pending check so handle_info(:check_plugin, _) can resolve.
              Process.send_after(self(), {:check_plugin, module, 0}, 1)

              new_plugins =
                Map.update(state.plugins, module, %{status: :crashed, opts: []}, fn entry ->
                  %{entry | status: :crashed}
                end)

              {:noreply, %{state | plugins: new_plugins, monitors: monitors_after_pop}}
            end
        end
    end
  end

  # Phase 05.3 D-03 follow-up — re-check after crash when Registry.lookup
  # returned [] at :DOWN time (supervisor restart was in progress).
  # Retries up to 20 times at 5ms intervals (~100ms total) to handle the race
  # between the BEAM delivering :DOWN and the DynamicSupervisor completing its
  # automatic :transient restart.
  @impl GenServer
  def handle_info({:check_plugin, module, retries}, state) do
    case Registry.lookup(Eclipse.PluginRegistry, module) do
      [{new_pid, _value} | _] when is_pid(new_pid) ->
        # Supervisor restart succeeded and the new pid is now registered.
        new_ref = Process.monitor(new_pid)

        new_monitors = Map.put(state.monitors, new_ref, module)

        new_plugins =
          Map.update(state.plugins, module, %{status: :running, opts: []}, fn entry ->
            %{entry | status: :running}
          end)

        Logger.debug(
          "Eclipse.PluginManager: plugin #{inspect(module)} confirmed restarted " <>
            "by supervisor (re-monitored on check, attempt #{retries + 1})"
        )

        broadcast_chain_changed_for(module)
        {:noreply, %{state | plugins: new_plugins, monitors: new_monitors}}

      [] when retries < 20 ->
        # Still not visible; supervisor restart may still be in progress.
        Process.send_after(self(), {:check_plugin, module, retries + 1}, 5)
        {:noreply, state}

      [] ->
        # Exhausted retries — supervisor likely exhausted max_restarts.
        # WR-02 fix: broadcast :chain_changed here so ConnectionHandlers evict
        # the crashed plugin from their cached chains. Without this broadcast,
        # handlers whose cache was last set with the plugin :running continue
        # calling process/2 on a module whose process is dead. The :crashed
        # status was set at :DOWN receipt but that path intentionally deferred
        # the broadcast, expecting check_plugin to succeed quickly (D-04).
        # When the retry loop exhausts, we must fire the broadcast explicitly.
        Logger.warning(
          "Eclipse.PluginManager: plugin #{inspect(module)} crashed and did not " <>
            "restart after #{retries + 1} attempts (supervisor exhausted max_restarts)"
        )

        broadcast_chain_changed_for(module)
        {:noreply, state}
    end
  end

  # Phase 05.3 D-06 — re-monitor poll for TriggerDispatcher.
  # Triggered by Process.send_after from init/1 or the dispatcher :DOWN clause.
  # When the dispatcher's pid becomes non-nil we re-monitor and broadcast
  # :chain_changed for both directions (D-07: SECOND broadcast — :DOWN was
  # the first; this is the post-restart recovery announcement).
  @impl GenServer
  def handle_info(:check_dispatcher, state) do
    case Process.whereis(Eclipse.Middleware.TriggerDispatcher) do
      nil ->
        # Still down. Try again shortly. Cap retries via the :dispatcher_retries
        # counter to avoid runaway loops if the dispatcher exhausted max_restarts.
        # CR-02: :dispatcher_retries is now in the documented state shape so
        # direct field access replaces Map.get/3 with a default.
        retries = state.dispatcher_retries

        if retries < 50 do
          Process.send_after(self(), :check_dispatcher, 100)
          {:noreply, %{state | dispatcher_retries: retries + 1}}
        else
          Logger.error(
            "Eclipse.PluginManager: TriggerDispatcher did not restart after 50 attempts — " <>
              "supervisor likely exhausted max_restarts. Triggers will not fire on this proxy " <>
              "until the application is restarted."
          )

          {:noreply, %{state | dispatcher_retries: 0}}
        end

      pid when is_pid(pid) ->
        ref = Process.monitor(pid)

        Logger.debug(
          "Eclipse.PluginManager: TriggerDispatcher re-monitored after restart " <>
            "(D-06 / WR-03) — broadcasting :chain_changed (post-restart recovery)"
        )

        broadcast_chain_changed(:server)
        broadcast_chain_changed(:client)

        {:noreply, %{state | dispatcher_monitor: ref, dispatcher_retries: 0}}
    end
  end

  @impl GenServer
  def handle_info({:"ETS-TRANSFER", table, _from_pid, _heir_data}, state) do
    # Phase 05.2 Plan 05 + REVIEW REVISION (Concern #2): the trigger registry
    # stores triggers in three source-bucketed named tables —
    # `:eclipse_triggers_line`, `:eclipse_triggers_prompt`,
    # `:eclipse_triggers_gmcp`. When `Eclipse.Middleware.TriggerDispatcher`
    # crashes, those tables heir-transfer here. Per Pitfall 3 recommendation
    # (b), we delete-and-let-plugins-re-emit:
    #   * Declarative `@trigger`s re-register on plugin restart (Req. 8 —
    #     `__eclipse_register_triggers__/0` is invoked from plugin init/1).
    #   * Imperative triggers are LOST (gemini Concern, LOW — documented as
    #     load-bearing constraint in Eclipse.Triggers.@moduledoc per
    #     REVIEW REVISION).
    # Same delete behavior for any other inherited tables (e.g. crashed plugin
    # ETS state) — the dispatcher / plugin will recreate on restart.
    #
    # Phase 6.2 fix — ownership guard. For named public tables, `:ets.delete(tid)`
    # operates by name from ANY process (named-table delete is not owner-gated).
    # If this :ETS-TRANSFER was queued while PluginManager was busy AND the
    # original table got deleted by a different path AND a fresh plugin start
    # already created a new table with the same name, an unguarded delete here
    # would destroy the NEW table. Guard by checking that PluginManager is still
    # the owner — if not, the table was already recreated and this handler must
    # not touch it. `:ets.info(table, :owner)` returns `:undefined` if the table
    # is gone (still a no-op).
    self = self()

    case :ets.info(table, :owner) do
      ^self ->
        try do
          :ets.delete(table)
        rescue
          ArgumentError -> :ok
        end

      _other ->
        :ok
    end

    {:noreply, state}
  end

  @impl GenServer
  def terminate(reason, _state) do
    Logger.info("Eclipse: PluginManager terminating — #{inspect(reason)}")
    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Build topological load order using :digraph / :digraph_utils.
  # ALWAYS calls :digraph.delete/1 in `after` to prevent ETS table leaks (T-03-05).
  defp build_load_order(plugin_specs) do
    g = :digraph.new()

    try do
      for {mod, _deps} <- plugin_specs, do: :digraph.add_vertex(g, mod)
      add_edges_and_sort(g, plugin_specs)
    after
      # CRITICAL: always delete the digraph — it owns ETS tables.
      # Leaking them across repeated load/1 calls exhausts ETS capacity (Pitfall 5).
      :digraph.delete(g)
    end
  end

  defp add_edges_and_sort(g, plugin_specs) do
    # Check for missing deps (deps not present as vertices in the graph = not in load list)
    missing =
      Enum.find_value(plugin_specs, fn {mod, deps} ->
        Enum.find_value(deps, fn dep ->
          if :digraph.vertex(g, dep) == false do
            {:missing_dep, mod, dep}
          end
        end)
      end)

    case missing do
      {:missing_dep, mod, dep} ->
        {:error, {:missing_dep, mod, dep}}

      nil ->
        # Add directed edges: dep -> mod (dep must be loaded before mod)
        for {mod, deps} <- plugin_specs, dep <- deps do
          :digraph.add_edge(g, dep, mod)
        end

        case :digraph_utils.topsort(g) do
          false ->
            cycles = :digraph_utils.cyclic_strong_components(g)
            {:error, {:circular_deps, cycles}}

          order ->
            {:ok, order}
        end
    end
  end

  # Compute the cluster of modules that cannot be started because of a missing dep.
  # This includes the direct failing module and all modules that depend on it.
  defp compute_failing_cluster(plugin_specs, failing_mod) do
    # Build a simple adjacency map: module -> [modules that depend on it]
    dependents =
      Enum.reduce(plugin_specs, %{}, fn {mod, deps}, acc ->
        Enum.reduce(deps, acc, fn dep, inner_acc ->
          Map.update(inner_acc, dep, [mod], &[mod | &1])
        end)
      end)

    # BFS/DFS to find all transitive dependents of failing_mod
    reachable([failing_mod], dependents, MapSet.new([failing_mod]))
  end

  defp reachable([], _dependents, visited), do: MapSet.to_list(visited)

  defp reachable([mod | rest], dependents, visited) do
    children = Map.get(dependents, mod, [])
    new_children = Enum.reject(children, &MapSet.member?(visited, &1))
    new_visited = Enum.reduce(new_children, visited, &MapSet.put(&2, &1))
    reachable(rest ++ new_children, dependents, new_visited)
  end

  # Start a list of {module, opts} tuples in the order given.
  # Returns {new_state, started_modules}.
  defp start_modules_in_order(ordered_specs, state) do
    Enum.reduce(ordered_specs, {state, []}, fn {mod, opts}, {acc_state, acc_started} ->
      case Eclipse.PluginSupervisor.start_plugin(mod, opts) do
        {:ok, pid} ->
          ref = Process.monitor(pid)
          new_monitors = Map.put(acc_state.monitors, ref, mod)
          new_plugins = Map.put(acc_state.plugins, mod, %{status: :running, opts: opts})
          new_state = %{acc_state | plugins: new_plugins, monitors: new_monitors}
          {new_state, [mod | acc_started]}

        {:error, reason} ->
          Logger.warning(
            "Eclipse.PluginManager: failed to start #{inspect(mod)} — #{inspect(reason)}"
          )

          {acc_state, acc_started}
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Middleware chain composition (Plan 06 — D-20)
  # ---------------------------------------------------------------------------

  defp middleware_for_direction?(mod, direction) do
    if function_exported?(mod, :__eclipse_middleware__, 0) do
      direction in mod.__eclipse_middleware__().direction
    else
      false
    end
  end

  defp middleware_priority(mod) do
    if function_exported?(mod, :__eclipse_middleware__, 0) do
      mod.__eclipse_middleware__().priority
    else
      # Reactive plugins should never reach this; default to a reasonable middle.
      100
    end
  end

  # REVIEW REVISION (Plan 03 gemini Suggestion 1) — composes with the default
  # `__eclipse_table__/0 -> nil` injected by `use Eclipse.Middleware`. The
  # `function_exported?` guard always succeeds for any module that used
  # `use Eclipse.Middleware`, AND the case-clause `_ -> nil` handles both:
  #   * the macro's default `nil` (middleware that don't own ETS)
  #   * an atom whose ETS table doesn't yet exist (`:ets.whereis/1` returns
  #     `:undefined`)
  # Plan 05's `Eclipse.Middleware.TriggerDispatcher` overrides this to return
  # `:eclipse_triggers_line` (its canonical "primary" bucket) — resolved via
  # `:ets.whereis/1` to confirm the table is alive.
  defp middleware_table(mod) do
    if function_exported?(mod, :__eclipse_table__, 0) do
      case mod.__eclipse_table__() do
        atom when is_atom(atom) and not is_nil(atom) ->
          case :ets.whereis(atom) do
            :undefined -> nil
            _tid -> atom
          end

        _ ->
          # nil from Plan 03's default OR any non-atom return.
          nil
      end
    else
      nil
    end
  end

  # Plan 05's TriggerDispatcher is supervised under Eclipse.Application directly,
  # not loaded via PluginManager. It is therefore not in `state.plugins`. Inject
  # it into the appropriate direction chain when alive — process/2 will sort
  # itself into the right slot via its declared priority.
  defp maybe_add_trigger_dispatcher(chain, direction) do
    cond do
      not function_exported?(Eclipse.Middleware.TriggerDispatcher, :__eclipse_middleware__, 0) ->
        chain

      Process.whereis(Eclipse.Middleware.TriggerDispatcher) == nil ->
        chain

      not middleware_for_direction?(Eclipse.Middleware.TriggerDispatcher, direction) ->
        chain

      Enum.any?(chain, fn {mod, _table} -> mod == Eclipse.Middleware.TriggerDispatcher end) ->
        chain

      true ->
        [
          {Eclipse.Middleware.TriggerDispatcher,
           middleware_table(Eclipse.Middleware.TriggerDispatcher)}
          | chain
        ]
    end
  end

  # ---------------------------------------------------------------------------
  # Chain-rebuild PubSub broadcast (Plan 06 — D-20)
  # ---------------------------------------------------------------------------

  # Per RESEARCH.md "Code Examples — Registry-based PubSub" + D-20 — broadcast
  # `{:chain_changed, direction}` to every subscriber on the well-known
  # `Eclipse.PluginRegistry` key `:middleware_chain_changed`. Subscribers are
  # `Eclipse.ConnectionHandler` processes that registered at init/1 to refresh
  # their cached middleware chains.
  defp broadcast_chain_changed(direction) when direction in [:server, :client] do
    Registry.dispatch(Eclipse.PluginRegistry, :middleware_chain_changed, fn entries ->
      for {pid, _} <- entries, do: send(pid, {:chain_changed, direction})
    end)
  end

  defp broadcast_chain_changed_for(mod) do
    if function_exported?(mod, :__eclipse_middleware__, 0) do
      for direction <- mod.__eclipse_middleware__().direction do
        broadcast_chain_changed(direction)
      end
    end

    :ok
  end

  defp broadcast_chain_changed_for_modules(modules) do
    Enum.each(modules, &broadcast_chain_changed_for/1)
  end
end
