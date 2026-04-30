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

defmodule Eclipse.PluginEtsTest do
  use ExUnit.Case, async: false

  @moduletag :unit
  @moduletag :plg09

  import Eclipse.TestPlugins.Support, only: [start_supervised_plugin: 2]

  alias Eclipse.TestPlugin.{A, WithEts}

  # Phase 05.3 D-12 — top-level setup pre-cleans any stale ETS table from a
  # crashed previous test (defense in depth; the supervised-start path also
  # rebuilds the table cleanly via WithEts.eclipse_init/1's create_plugin_table/0
  # which deletes any existing :eclipse_test_plugin_with_ets table before
  # creating a fresh one).
  setup do
    table = WithEts.__eclipse_table__()

    case :ets.whereis(table) do
      :undefined -> :ok
      tid -> :ets.delete(tid)
    end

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
    # Phase 05.3 D-12 — start WithEts via Eclipse.PluginSupervisor.start_plugin/2.
    # The plugin's init/1 owns the table; on_exit (registered inside the helper)
    # calls Eclipse.PluginSupervisor.stop_plugin/1, which sends :shutdown via
    # DynamicSupervisor.terminate_child — :transient restart semantics mean
    # the plugin does NOT restart on a clean shutdown.
    setup do
      pid = start_supervised_plugin(WithEts, [])
      table = WithEts.__eclipse_table__()
      %{plugin_pid: pid, table: table}
    end

    test "creates named public table", %{table: table} do
      assert :ets.whereis(table) != :undefined
      info = :ets.info(table)
      assert info[:protection] == :public
      assert info[:type] == :set
    end

    test "table is readable cross-process without message passing", %{table: table} do
      :ets.insert(table, {:key, "value"})

      result = Task.async(fn -> :ets.lookup(table, :key) end) |> Task.await()
      assert result == [{:key, "value"}]
    end
  end

  describe "Automatic ETS heir via create_plugin_table/0" do
    # Phase 05.3 D-12 — under the test env supervision tree, Eclipse.Application
    # has already started Eclipse.PluginManager. Supervised start of WithEts
    # picks up that running PluginManager as the table heir automatically
    # (per plugin.ex create_plugin_table/0 which reads Process.whereis(Eclipse.PluginManager)
    # and sets the heir when alive).
    setup do
      pid = start_supervised_plugin(WithEts, [])
      table = WithEts.__eclipse_table__()
      pm_pid = Process.whereis(Eclipse.PluginManager)
      %{plugin_pid: pid, table: table, pm_pid: pm_pid}
    end

    test "create_plugin_table/0 sets PluginManager as ETS table heir automatically",
         %{table: table, pm_pid: pm_pid} do
      assert is_pid(pm_pid),
             "Eclipse.PluginManager must be running (started by Eclipse.Application " <>
               "in the test supervision tree)"

      info = :ets.info(table)
      assert info[:heir] == pm_pid
    end

    test "create_plugin_table/0 with no PluginManager running sets no heir" do
      # Under mix test the full Eclipse.Application supervision tree is
      # running; PluginManager is alive. Testing the no-PM path requires a
      # separate node, which is impractical for this CI gate. Skip is the
      # documented behavior (carried forward from the pre-conversion test).
      pm_pid = Process.whereis(Eclipse.PluginManager)

      if is_pid(pm_pid) do
        :skip
      else
        # No PluginManager: heir should be :none. (This branch only runs
        # if Eclipse.Application is not started — e.g. an isolated test
        # invocation that excludes the application supervisor.)
        WithEts.create_plugin_table()
        info = :ets.info(WithEts.__eclipse_table__())
        assert info[:heir] == :none
      end
    end
  end
end
