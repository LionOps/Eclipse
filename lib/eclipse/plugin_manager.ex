defmodule Eclipse.PluginManager do
  @moduledoc """
  GenServer that owns plugin lifecycle state, implements dependency-ordered loading
  via :digraph/:digraph_utils, and dispatches connection lifecycle events to all
  running plugins via Registry.

  PluginManager monitors each plugin process it starts so its state stays in sync
  with actual process state when plugins crash or exceed restart limits.

  ## State shape

      %{
        plugins: %{module => %{status: :running | :stopped | :crashed, opts: keyword()}},
        monitors: %{reference => module}  # reverse map: monitor ref -> module atom
      }

  ## Plugin status lifecycle

  - `:running` — process is alive and registered in PluginRegistry
  - `:stopped` — cleanly stopped via stop/1 (process exited :normal)
  - `:crashed` — process exited abnormally (or exceeded max_restarts)

  When DynamicSupervisor exhausts max_restarts, the plugin process stays :crashed
  in PluginManager state — signaling to operators that manual intervention is needed.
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
  Dispatch `{:__eclipse_connected__, conn_pid}` to all running plugins via send/2.
  Plugins receive this in their `handle_info/2` clause, which delegates to
  `handle_connected/2`.
  """
  def notify_connected(conn_pid) do
    GenServer.cast(__MODULE__, {:connected, conn_pid})
  end

  @doc """
  Dispatch `:__eclipse_disconnected__` to all running plugins via send/2.
  Plugins receive this in their `handle_info/2` clause, which delegates to
  `handle_disconnected/1`.
  """
  def notify_disconnected do
    GenServer.cast(__MODULE__, :disconnected)
  end

  @doc """
  Dispatch a proxy command string to all running plugins via handle_client_command/2.
  Plugins receive this as {:__eclipse_client_command__, command} in their handle_info/2,
  which delegates to handle_client_command/2.
  Phase 4 placeholder — Phase 6 STR-07 proxy command layer replaces this mechanism.
  """
  def dispatch_command(command) when is_binary(command) do
    GenServer.cast(__MODULE__, {:proxy_command, command})
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init(_opts) do
    {:ok, %{plugins: %{}, monitors: %{}}}
  end

  @impl GenServer
  def handle_call({:load, modules}, _from, state) do
    # Build plugin specs: [{module, [dep_module, ...]}]
    plugin_specs =
      Enum.map(modules, fn mod ->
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

        {new_state, _started} = start_modules_in_order(independent_specs, state)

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
        ordered_specs = Enum.map(order, fn mod -> {mod, []} end)
        {new_state, _started} = start_modules_in_order(ordered_specs, state)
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
    Eclipse.PluginSupervisor.stop_plugin(module)

    new_plugins =
      Map.update(state.plugins, module, %{status: :stopped, opts: []}, fn entry ->
        %{entry | status: :stopped}
      end)

    {:reply, :ok, %{state | plugins: new_plugins}}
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

    {:reply, :ok, %{state | plugins: new_plugins, monitors: new_monitors}}
  end

  @impl GenServer
  def handle_call(:list, _from, state) do
    {:reply, state.plugins, state}
  end

  @impl GenServer
  def handle_cast({:connected, conn_pid}, state) do
    dispatch_to_all({:__eclipse_connected__, conn_pid})
    {:noreply, state}
  end

  @impl GenServer
  def handle_cast(:disconnected, state) do
    dispatch_to_all(:__eclipse_disconnected__)
    {:noreply, state}
  end

  @impl GenServer
  def handle_cast({:proxy_command, command}, state) do
    dispatch_to_all({:__eclipse_client_command__, command})
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _monitors} ->
        # Unknown monitor ref — ignore
        {:noreply, state}

      {module, monitors} ->
        new_status = if reason in [:normal, :shutdown], do: :stopped, else: :crashed

        if new_status == :crashed do
          Logger.warning(
            "Eclipse.PluginManager: plugin #{inspect(module)} crashed — " <>
              "reason: #{inspect(reason)}"
          )
        else
          Logger.debug(
            "Eclipse.PluginManager: plugin #{inspect(module)} stopped (#{inspect(reason)})"
          )
        end

        new_plugins =
          Map.update(state.plugins, module, %{status: new_status, opts: []}, fn entry ->
            %{entry | status: new_status}
          end)

        {:noreply, %{state | plugins: new_plugins, monitors: monitors}}
    end
  end

  @impl GenServer
  def handle_info({:"ETS-TRANSFER", table, _from_pid, _heir_data}, state) do
    :ets.delete(table)
    {:noreply, state}
  rescue
    _ -> {:noreply, state}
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

  # Dispatch a message to all registered plugin processes via send/2.
  # Uses Registry.select/2 with a match-all spec to enumerate all entries.
  # send/2 (not GenServer.cast) is used so plugins receive the message in
  # handle_info/2, not handle_cast/2 (RESEARCH.md Pitfall 4).
  defp dispatch_to_all(message) do
    Eclipse.PluginRegistry
    |> Registry.select([{{:_, :"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.each(fn {pid, _} ->
      if Process.alive?(pid), do: send(pid, message)
    end)
  end
end
