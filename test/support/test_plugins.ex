defmodule Eclipse.TestPlugin.A do
  @moduledoc "Minimal test plugin with no deps."
  use Eclipse.Plugin, name: :test_plugin_a, deps: []
end

defmodule Eclipse.TestPlugin.B do
  @moduledoc "Test plugin that declares a dependency on Eclipse.TestPlugin.A."
  use Eclipse.Plugin, name: :test_plugin_b, deps: [Eclipse.TestPlugin.A]
end

defmodule Eclipse.TestPlugin.WithState do
  @moduledoc "Test plugin that overrides eclipse_init to add custom state keys."
  use Eclipse.Plugin, name: :test_plugin_with_state, deps: []

  @impl Eclipse.Plugin
  def eclipse_init(_opts) do
    {:ok, %{__eclipse__: %{name: :test_plugin_with_state, deps: []}, counter: 0}}
  end
end

defmodule Eclipse.TestPlugin.Crasher do
  @moduledoc "Test plugin that crashes on a :crash cast — used to verify crash isolation."
  use Eclipse.Plugin, name: :test_plugin_crasher, deps: []

  @impl GenServer
  def handle_cast(:crash, _state), do: raise("deliberate crash")
end

defmodule Eclipse.TestPlugin.StateRetainer do
  @moduledoc """
  Test plugin that overrides handle_connected to retain state across reconnects.
  Demonstrates the D-05 override pattern for plugins that need to keep state.
  """
  use Eclipse.Plugin, name: :test_plugin_state_retainer, deps: []

  @impl Eclipse.Plugin
  def eclipse_init(_opts) do
    {:ok, %{__eclipse__: %{name: :test_plugin_state_retainer, deps: []}, retained: "original"}}
  end

  @impl Eclipse.Plugin
  def handle_connected(_conn_pid, state) do
    # Retains existing state instead of resetting (overrides D-05 default)
    {:ok, state}
  end
end

defmodule Eclipse.TestPlugin.WithConfig do
  @moduledoc "Test plugin with @eclipse_config schema and runtime/config state shape."
  use Eclipse.Plugin, name: :test_plugin_with_config, deps: []

  @eclipse_config [
    mount: [type: :atom, default: :horse],
    hp_threshold: [type: :pos_integer, default: 80]
  ]

  def __eclipse_config__, do: @eclipse_config

  @impl Eclipse.Plugin
  def eclipse_init(opts) do
    {:ok,
     %{
       __eclipse__: %{name: :test_plugin_with_config, deps: []},
       config: %{
         mount: Keyword.get(opts, :mount, :horse),
         hp_threshold: Keyword.get(opts, :hp_threshold, 80)
       },
       runtime: %{active: false}
     }}
  end
end

defmodule Eclipse.TestPlugin.ConnTracker do
  @moduledoc """
  Test plugin that tracks whether notify_connected has been called.
  Used in end-to-end integration tests to verify ConnectionHandler lifecycle wiring.
  """
  use Eclipse.Plugin, name: :test_plugin_conn_tracker, deps: []

  @impl Eclipse.Plugin
  def eclipse_init(_opts) do
    {:ok, %{__eclipse__: %{name: :test_plugin_conn_tracker, deps: []}, connected: false}}
  end

  @impl Eclipse.Plugin
  def handle_connected(_conn_pid, state) do
    {:ok, %{state | connected: true}}
  end

  @doc "Query whether this plugin has received a notify_connected call."
  def connected?(pid), do: GenServer.call(pid, :connected?)

  @impl GenServer
  def handle_call(:connected?, _from, state) do
    {:reply, state.connected, state}
  end
end
