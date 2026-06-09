defmodule Eclipse.Plugins.Core.Target do
  @moduledoc """
  BT target tracking plugin.

  Owns the current combat target value as a plugin so that it is independently
  supervised, hot-reloadable, and contributes to the BT Model via the
  Eclipse.BT.StateProvider behaviour.

  ## ETS table

  `:eclipse_core_target` — named, public, set, read_concurrency: true.
  Stores a single row: `{:target, value}` where value is binary | atom | nil.
  Written via GenServer.cast (async); read directly from ETS (hot-path safe).

  ## StateProvider integration

  domain/0 returns :target. build/1 does a direct ETS lookup — no GenServer.call.
  Called by Eclipse.BT.Loop on every prompt tick to assemble Eclipse.BT.Model.

  ## Atom-table safety

  GMCP-sourced target strings are stored as raw binaries. No String.to_atom/1
  on external input.
  """

  use Eclipse.Plugin, name: :eclipse_core_target, deps: []

  @behaviour Eclipse.BT.StateProvider

  alias Eclipse.BT.Loop, as: BTLoop
  alias Eclipse.{Trigger, Triggers}

  require Logger

  # ---------------------------------------------------------------------------
  # StateProvider callbacks
  # ---------------------------------------------------------------------------

  @impl Eclipse.BT.StateProvider
  def domain, do: :target

  @impl Eclipse.BT.StateProvider
  def build(_conn_pid) do
    case :ets.lookup(:eclipse_core_target, :target) do
      [{:target, value}] -> value
      [] -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc "Set the current combat target. Async cast; atom-table safe."
  @spec set_target(atom() | binary() | nil) :: :ok
  def set_target(value) do
    GenServer.cast(__MODULE__, {:set_target, value})
  end

  @doc "Return the current combat target. Direct ETS read — no GenServer call."
  @spec get_target() :: atom() | binary() | nil
  def get_target do
    case :ets.lookup(:eclipse_core_target, :target) do
      [{:target, value}] -> value
      [] -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Eclipse.Plugin callbacks
  # ---------------------------------------------------------------------------

  @impl Eclipse.Plugin
  def eclipse_init(_opts) do
    BTLoop.register_state_provider(__MODULE__,
      ets_table: :eclipse_core_target,
      initial: {:target, nil}
    )

    Eclipse.Events.subscribe(:eclipse_plugin_reloaded)
    register_gmcp_trigger()
    {:ok, %{}}
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl GenServer
  def handle_cast({:set_target, value}, state) do
    Logger.info("Core.Target: target override → #{inspect(value)}")
    :ets.insert(:eclipse_core_target, {:target, value})
    {:noreply, state}
  end

  @impl GenServer
  # GMCP intercept: Eclipse.BT.SetTarget
  # Target stored as raw binary — never atomized (atom-table safety).
  def handle_info({:trigger_match, :bt_set_target, _ctx, seg, _conn_pid}, state) do
    value = Map.get(seg.body || %{}, "target")
    Logger.info("Core.Target: GMCP SetTarget → #{inspect(value)}")
    :ets.insert(:eclipse_core_target, {:target, value})
    {:noreply, state}
  end

  # Re-register trigger after TriggerDispatcher restart.
  def handle_info({:eclipse_event, :eclipse_plugin_reloaded, _payload}, state) do
    register_gmcp_trigger()
    {:noreply, state}
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp register_gmcp_trigger do
    Triggers.register(%Trigger{
      owner: self(),
      id: :bt_set_target,
      source: :gmcp,
      direction: :client,
      pattern: "Eclipse.BT.SetTarget",
      effect: :gag,
      notify: self()
    })
  end
end
