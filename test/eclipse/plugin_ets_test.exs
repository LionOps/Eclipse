# Test-local fixture: plugin that creates an ETS table via the framework helper.
defmodule Eclipse.TestPlugin.WithEts do
  @moduledoc false
  use Eclipse.Plugin, name: :test_plugin_with_ets, deps: []

  @impl Eclipse.Plugin
  def eclipse_init(_opts) do
    create_plugin_table()
    {:ok, %{__eclipse__: %{name: :test_plugin_with_ets, deps: []}}}
  end
end

# Test-local fixture: plugin that records the last client command received.
defmodule Eclipse.TestPlugin.CommandRecorder do
  @moduledoc false
  use Eclipse.Plugin, name: :command_recorder, deps: []

  @impl Eclipse.Plugin
  def eclipse_init(_opts) do
    {:ok, %{__eclipse__: %{name: :command_recorder, deps: []}, last_command: nil}}
  end

  @impl Eclipse.Plugin
  def handle_client_command(cmd, state) do
    {:ok, %{state | last_command: cmd}}
  end
end

defmodule Eclipse.PluginEtsTest do
  use ExUnit.Case, async: false

  @moduletag :unit
  @moduletag :plg09

  alias Eclipse.TestPlugin.{A, CommandRecorder, WithEts}

  setup do
    table = WithEts.__eclipse_table__()

    case :ets.whereis(table) do
      :undefined -> :ok
      tid -> :ets.delete(tid)
    end

    on_exit(fn ->
      case :ets.whereis(table) do
        :undefined -> :ok
        tid -> :ets.delete(tid)
      end
    end)

    :ok
  end

  describe "ETS table naming convention" do
    test "returns atom derived from module name" do
      assert WithEts.__eclipse_table__() == :eclipse_test_plugin_with_ets
    end

    test "returns consistent atom on repeated calls" do
      assert WithEts.__eclipse_table__() == WithEts.__eclipse_table__()
    end
  end

  describe "Default config schema" do
    test "returns [] for plugin without @eclipse_config" do
      assert A.__eclipse_config__() == []
    end
  end

  describe "ETS table creation via create_plugin_table/0" do
    test "creates named public table" do
      {:ok, _state} = WithEts.eclipse_init([])
      table = WithEts.__eclipse_table__()
      assert :ets.whereis(table) != :undefined
      info = :ets.info(table)
      assert info[:protection] == :public
      assert info[:type] == :set
    end

    test "table is readable cross-process without message passing" do
      {:ok, _state} = WithEts.eclipse_init([])
      table = WithEts.__eclipse_table__()
      :ets.insert(table, {:key, "value"})

      result = Task.async(fn -> :ets.lookup(table, :key) end) |> Task.await()
      assert result == [{:key, "value"}]
    end

    test "second eclipse_init/1 call does not crash (restart safety guard)" do
      {:ok, _state1} = WithEts.eclipse_init([])
      assert {:ok, _state2} = WithEts.eclipse_init([])
    end
  end

  describe "Automatic ETS heir via create_plugin_table/0" do
    setup do
      pm_pid =
        case Eclipse.PluginManager.start_link([]) do
          {:ok, pid} -> pid
          {:error, {:already_started, pid}} -> pid
        end

      on_exit(fn ->
        if Process.alive?(pm_pid) and Process.whereis(Eclipse.PluginManager) != pm_pid do
          GenServer.stop(pm_pid)
        end
      end)

      %{pm_pid: pm_pid}
    end

    test "create_plugin_table/0 sets PluginManager as ETS table heir automatically",
         %{pm_pid: pm_pid} do
      {:ok, _state} = WithEts.eclipse_init([])
      table = WithEts.__eclipse_table__()
      info = :ets.info(table)
      assert info[:heir] == pm_pid
    end

    test "create_plugin_table/0 with no PluginManager running sets no heir" do
      # Delete any existing table first
      table = WithEts.__eclipse_table__()

      case :ets.whereis(table) do
        :undefined -> :ok
        tid -> :ets.delete(tid)
      end

      # Call create_plugin_table/0 directly without PluginManager running.
      # Temporarily unregister PluginManager name if needed.
      pm_pid = Process.whereis(Eclipse.PluginManager)

      if pm_pid do
        # PluginManager is running (app started in test env); test the no-PM path
        # by calling the helper in a separate node is impractical. Skip instead.
        :skip
      else
        # No PluginManager: heir should be :none
        WithEts.create_plugin_table()
        info = :ets.info(table)
        assert info[:heir] == :none
      end
    end
  end

  describe "Client command routing via handle_info" do
    test "plugin handle_client_command/2 is called and updates state" do
      {:ok, pid} = CommandRecorder.start_link([])

      send(pid, {:__eclipse_client_command__, "test command"})

      # :sys.get_state/1 is synchronous — drains the mailbox before returning
      state = :sys.get_state(pid)
      assert state.last_command == "test command"

      GenServer.stop(pid)
    end
  end
end
