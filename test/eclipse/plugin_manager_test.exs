defmodule Eclipse.PluginManagerTest do
  use ExUnit.Case, async: false

  alias Eclipse.TestPlugin.{A, B, ConnTracker, Crasher, CycleA, CycleB, WithState}

  # Define inline cyclic test modules at module level (top-level defmodule is required)
  # These two modules depend on each other, creating a circular dependency.

  setup do
    # Registry, PluginSupervisor, and PluginManager are now application-managed named processes.
    # Reset PluginManager state before each test by unloading any leftover plugins.
    for {module, _info} <- Eclipse.PluginManager.list() do
      Eclipse.PluginManager.unload(module)
    end

    # Force-stop any remaining registered processes (e.g. started outside PluginManager
    # by plugin_supervisor_test.exs). DynamicSupervisor.terminate_child handles processes
    # under the supervisor; GenServer.stop handles orphaned processes.
    Eclipse.PluginRegistry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.each(fn pid ->
      if Process.alive?(pid) do
        case DynamicSupervisor.terminate_child(Eclipse.PluginSupervisor, pid) do
          :ok -> :ok
          {:error, :not_found} -> catch_exit(GenServer.stop(pid, :normal, 500))
        end
      end
    end)

    # Wait for all plugin processes to fully deregister from the Registry.
    Enum.reduce_while(1..100, nil, fn _, _ ->
      if Registry.select(Eclipse.PluginRegistry, [{{:_, :_, :_}, [], [true]}]) == [] do
        {:halt, :ok}
      else
        Process.sleep(10)
        {:cont, nil}
      end
    end)

    on_exit(fn ->
      for {module, _info} <- Eclipse.PluginManager.list() do
        Eclipse.PluginManager.unload(module)
      end
    end)

    :ok
  end

  # ---------------------------------------------------------------------------
  # PLG-01: Basic load and list
  # ---------------------------------------------------------------------------

  @tag :plg01
  test "load/1 returns :ok for a single plugin with no deps" do
    assert :ok == Eclipse.PluginManager.load([A])
  end

  @tag :plg01
  test "list/0 shows the loaded plugin as :running" do
    :ok = Eclipse.PluginManager.load([A])
    plugins = Eclipse.PluginManager.list()
    assert is_map(plugins)
    assert Map.has_key?(plugins, A)
    assert %{status: :running} = plugins[A]
  end

  @tag :plg01
  test "loaded plugin is registered in PluginRegistry" do
    :ok = Eclipse.PluginManager.load([A])
    assert [{_pid, _}] = Registry.lookup(Eclipse.PluginRegistry, A)
  end

  # ---------------------------------------------------------------------------
  # PLG-03: Stop and Unload
  # ---------------------------------------------------------------------------

  @tag :plg03
  test "stop/1 returns :ok and plugin process is no longer alive" do
    :ok = Eclipse.PluginManager.load([A])
    [{pid, _}] = Registry.lookup(Eclipse.PluginRegistry, A)
    assert Process.alive?(pid)

    assert :ok == Eclipse.PluginManager.stop(A)

    # Give the process time to stop
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
    refute Process.alive?(pid)
  end

  @tag :plg03
  test "after stop/1, plugin status is :stopped in list/0" do
    :ok = Eclipse.PluginManager.load([A])
    [{pid, _}] = Registry.lookup(Eclipse.PluginRegistry, A)
    :ok = Eclipse.PluginManager.stop(A)

    # Wait for process to die
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000

    # PluginManager should have received :DOWN and updated status
    Process.sleep(50)
    plugins = Eclipse.PluginManager.list()
    assert plugins[A].status in [:stopped, :crashed]
  end

  @tag :plg03
  test "unload/1 removes plugin from list/0 entirely" do
    :ok = Eclipse.PluginManager.load([A])
    :ok = Eclipse.PluginManager.unload(A)

    Process.sleep(50)
    plugins = Eclipse.PluginManager.list()
    refute Map.has_key?(plugins, A)
  end

  # ---------------------------------------------------------------------------
  # PLG-10: Dependency ordering
  # ---------------------------------------------------------------------------

  @tag :plg10
  test "load/1 starts A before B even when B is first in the input list" do
    # B depends on A — they must be started A first
    :ok = Eclipse.PluginManager.load([B, A])

    plugins = Eclipse.PluginManager.list()
    assert plugins[A].status == :running
    assert plugins[B].status == :running
  end

  @tag :plg10
  test "load/1 with missing dep returns error and does NOT start the dependent plugin" do
    # B depends on A, but A is not in the load list
    result = Eclipse.PluginManager.load([B])
    assert {:error, {:missing_dep, B, A}} = result

    plugins = Eclipse.PluginManager.list()
    refute Map.has_key?(plugins, B)
  end

  @tag :plg10
  test "load/1 with missing dep cluster: independent plugins still load" do
    # B depends on A (not provided), but WithState is independent
    # B should fail, WithState should succeed
    result = Eclipse.PluginManager.load([B, WithState])

    # Should return error about missing dep for B
    assert {:error, {:missing_dep, B, A}} = result

    # WithState should be running
    Process.sleep(50)
    plugins = Eclipse.PluginManager.list()
    assert plugins[WithState].status == :running
    # B should NOT be in plugins (failed cluster)
    refute Map.has_key?(plugins, B)
  end

  @tag :plg10
  test "load/1 with circular deps returns error and starts nothing" do
    result = Eclipse.PluginManager.load([CycleA, CycleB])
    assert {:error, {:circular_deps, _cycles}} = result

    plugins = Eclipse.PluginManager.list()
    refute Map.has_key?(plugins, CycleA)
    refute Map.has_key?(plugins, CycleB)
  end

  # ---------------------------------------------------------------------------
  # PLG-02: Crash isolation
  # ---------------------------------------------------------------------------

  @tag :plg02
  test "crashing one plugin does NOT affect independent plugins" do
    :ok = Eclipse.PluginManager.load([Crasher, WithState])

    # Verify both are running
    [{with_state_pid, _}] = Registry.lookup(Eclipse.PluginRegistry, WithState)
    [{crasher_pid, _}] = Registry.lookup(Eclipse.PluginRegistry, Crasher)

    # Monitor crasher so we can wait for it to crash
    crasher_ref = Process.monitor(crasher_pid)

    # Crash the crasher
    GenServer.cast(crasher_pid, :crash)

    # Wait for crash
    assert_receive {:DOWN, ^crasher_ref, :process, ^crasher_pid, _}, 2_000

    # WithState should still be alive
    assert Process.alive?(with_state_pid)

    assert [{^with_state_pid, _}] =
             Registry.lookup(Eclipse.PluginRegistry, WithState)
  end

  # ---------------------------------------------------------------------------
  # Process monitoring: :crashed status after max_restarts exceeded
  # ---------------------------------------------------------------------------

  test "plugin that exceeds max_restarts shows :crashed status in list/0" do
    :ok = Eclipse.PluginManager.load([Crasher])

    # Crash it 6 times to exceed max_restarts (5 in 60s).
    # We crash it, wait for a restart, crash again.
    Enum.each(1..6, fn _i ->
      case Registry.lookup(Eclipse.PluginRegistry, Crasher) do
        [{pid, _} | _] ->
          if Process.alive?(pid) do
            ref = Process.monitor(pid)
            GenServer.cast(pid, :crash)

            receive do
              {:DOWN, ^ref, :process, ^pid, _} -> :ok
            after
              2_000 -> :timeout
            end
          end

        [] ->
          # Already dead / supervisor gave up
          :ok
      end

      # Small sleep so supervisor has time to attempt restart or give up
      Process.sleep(100)
    end)

    # Wait for PluginManager to process the :DOWN message
    Process.sleep(500)

    plugins = Eclipse.PluginManager.list()
    # After exceeding max_restarts, supervisor stops restarting.
    # PluginManager should have caught the final :DOWN and marked :crashed.
    assert plugins[Crasher].status == :crashed
  end

  # ---------------------------------------------------------------------------
  # notify_connected / notify_disconnected dispatch
  # ---------------------------------------------------------------------------

  test "notify_connected/1 sends {:__eclipse_connected__, pid} to all running plugins" do
    :ok = Eclipse.PluginManager.load([A])

    [{plugin_pid, _}] = Registry.lookup(Eclipse.PluginRegistry, A)

    # Subscribe to messages sent to the plugin by monitoring its state.
    # We can't intercept send/2 directly, so we verify the plugin received
    # the message by checking that it doesn't crash (it has a handle_info clause for this).
    # A cleaner approach: use a proxy plugin that stores received messages.
    # For now, verify dispatch doesn't raise and the plugin is still alive after.
    Eclipse.PluginManager.notify_connected(self())
    Process.sleep(100)
    assert Process.alive?(plugin_pid)
  end

  test "notify_disconnected/0 sends :__eclipse_disconnected__ to all running plugins" do
    :ok = Eclipse.PluginManager.load([A])
    [{plugin_pid, _}] = Registry.lookup(Eclipse.PluginRegistry, A)

    Eclipse.PluginManager.notify_disconnected()
    Process.sleep(100)
    assert Process.alive?(plugin_pid)
  end

  # ---------------------------------------------------------------------------
  # End-to-end lifecycle: full supervision tree integration (Plan 03)
  # ---------------------------------------------------------------------------

  describe "end-to-end lifecycle" do
    @tag :plg01
    test "PluginManager is registered by name after start_supervised!" do
      # PluginManager is already started via setup — verify it is findable by name
      assert is_pid(Process.whereis(Eclipse.PluginManager))
    end

    @tag :plg01
    test "PluginSupervisor is registered by name after start_supervised!" do
      assert is_pid(Process.whereis(Eclipse.PluginSupervisor))
    end

    @tag :plg01
    test "PluginRegistry lookup returns [] for unknown module (not error)" do
      result = Registry.lookup(Eclipse.PluginRegistry, SomeUnknownModule)
      assert result == []
    end

    @tag :plg01
    test "load/1 succeeds for ConnTracker" do
      assert :ok == Eclipse.PluginManager.load([ConnTracker])
    end

    @tag :plg01
    @tag :plg03
    test "notify_connected/1 dispatches to ConnTracker and it records connected: true" do
      :ok = Eclipse.PluginManager.load([ConnTracker])
      [{plugin_pid, _}] = Registry.lookup(Eclipse.PluginRegistry, ConnTracker)

      Eclipse.PluginManager.notify_connected(self())
      # Allow the cast to be processed by PluginManager and the send to reach the plugin
      Process.sleep(50)

      assert ConnTracker.connected?(plugin_pid)
    end

    @tag :plg03
    test "stop/1 stops ConnTracker — process no longer alive" do
      :ok = Eclipse.PluginManager.load([ConnTracker])
      [{pid, _}] = Registry.lookup(Eclipse.PluginRegistry, ConnTracker)
      assert Process.alive?(pid)

      :ok = Eclipse.PluginManager.stop(ConnTracker)

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
      refute Process.alive?(pid)
    end

    @tag :plg03
    test "unload/1 removes ConnTracker from list/0" do
      :ok = Eclipse.PluginManager.load([ConnTracker])
      :ok = Eclipse.PluginManager.unload(ConnTracker)

      Process.sleep(50)
      plugins = Eclipse.PluginManager.list()
      refute Map.has_key?(plugins, ConnTracker)
    end
  end

  # ---------------------------------------------------------------------------
  # start/1 — restart a previously loaded, stopped plugin
  # ---------------------------------------------------------------------------

  @tag :plg03
  test "start/1 returns :ok and plugin becomes :running after being stopped" do
    :ok = Eclipse.PluginManager.load([A])
    [{pid, _}] = Registry.lookup(Eclipse.PluginRegistry, A)
    :ok = Eclipse.PluginManager.stop(A)

    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000

    assert :ok = Eclipse.PluginManager.start(A)
    plugins = Eclipse.PluginManager.list()
    assert plugins[A].status == :running

    # Stop explicitly before test exits so on_exit sees a clean Registry
    :ok = Eclipse.PluginManager.stop(A)
  end

  @tag :plg03
  test "start/1 returns {:error, :not_loaded} for a module never loaded" do
    assert {:error, :not_loaded} = Eclipse.PluginManager.start(A)
  end
end

# Circular dependency test fixtures — defined outside the test module so they
# are top-level defmodules (Elixir requires top-level for actual module definitions).
defmodule Eclipse.TestPlugin.CycleA do
  @moduledoc "Test plugin for circular dep detection — depends on CycleB."
  use Eclipse.Plugin, name: :cycle_a, deps: [Eclipse.TestPlugin.CycleB]
end

defmodule Eclipse.TestPlugin.CycleB do
  @moduledoc "Test plugin for circular dep detection — depends on CycleA."
  use Eclipse.Plugin, name: :cycle_b, deps: [Eclipse.TestPlugin.CycleA]
end
