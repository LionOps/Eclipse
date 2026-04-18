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
    DynamicSupervisor.init(
      strategy: :one_for_one,
      max_restarts: 5,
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

    DynamicSupervisor.start_child(__MODULE__, child_spec)
  end

  @doc """
  Stop a plugin by module name. Uses Registry to find the PID.

  Returns `:ok` on success, `{:error, :not_found}` if the plugin is not running.
  """
  def stop_plugin(module) do
    case Registry.lookup(Eclipse.PluginRegistry, module) do
      [{pid, _} | _] ->
        if Process.alive?(pid) do
          DynamicSupervisor.terminate_child(__MODULE__, pid)
        else
          {:error, :not_found}
        end

      [] ->
        {:error, :not_found}
    end
  end
end
