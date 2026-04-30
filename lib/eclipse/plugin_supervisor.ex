defmodule Eclipse.PluginSupervisor do
  @moduledoc """
  DynamicSupervisor that owns all plugin GenServer processes.

  Plugins start with `:transient` restart: they restart on abnormal exit (crash)
  but NOT on normal exit (clean stop via stop_plugin/1 or PluginManager.stop/1).

  `max_restarts: 5, max_seconds: 60` — a plugin crashing more than 5 times in 60
  seconds stops restarting and the supervisor logs the shutdown. This caps runaway
  restart loops for misbehaving combat plugins (RESEARCH.md T-03-02 / D mitigate).

  ## Child spec override

  `start_plugin/2` always passes an explicit child_spec map with `restart: :transient`.
  Do NOT call `DynamicSupervisor.start_child(__MODULE__, {module, opts})` — that uses
  the module's default `child_spec/1` which has `:permanent` restart (RESEARCH.md
  Pitfall 1 / Anti-Pattern).
  """

  use DynamicSupervisor
  require Logger

  def start_link(opts) do
    DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    # max_restarts: configurable via Application env so tests can set a higher value
    # without changing production behaviour. Default: 5 in 60 seconds (caps runaway
    # restart loops for misbehaving plugins — T-03-02 / D mitigate).
    # Test env sets a higher limit because crash-safety tests intentionally crash
    # PipelineCrasher and Crasher plugins multiple times across many test cases.
    max_restarts = Application.get_env(:eclipse, :plugin_supervisor_max_restarts, 5)

    DynamicSupervisor.init(
      strategy: :one_for_one,
      max_restarts: max_restarts,
      max_seconds: 60
    )
  end

  @doc """
  Start a plugin module as a supervised `:transient` process.

  The explicit child spec overrides the module's default (which would be `:permanent`).
  """
  def start_plugin(module, opts \\ []) do
    child_spec = %{
      id: module,
      start: {module, :start_link, [opts]},
      restart: :transient
    }

    case DynamicSupervisor.start_child(__MODULE__, child_spec) do
      {:ok, pid} ->
        # Synchronize with handle_continue so the caller knows the plugin is
        # fully initialized and registered in PluginRegistry before returning.
        # GenServer processes handle_continue before any mailbox message, so
        # :sys.get_state/1 returns only after registration is complete.
        :sys.get_state(pid)
        {:ok, pid}

      other ->
        other
    end
  end

  @doc """
  Stop a plugin by module name. Uses Registry to find the PID.

  Returns `:ok` on success, `{:error, :not_found}` if the plugin is not running.
  """
  def stop_plugin(module) do
    case Registry.lookup(Eclipse.PluginRegistry, module) do
      [{pid, _} | _] ->
        DynamicSupervisor.terminate_child(__MODULE__, pid)

      [] ->
        {:error, :not_found}
    end
  end
end
