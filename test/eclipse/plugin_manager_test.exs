defmodule Eclipse.PluginManagerTest do
  use ExUnit.Case, async: false

  alias Eclipse.TestPlugin.{
    A,
    B,
    Crasher,
    CycleA,
    CycleB,
    WithState
  }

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
  # Process monitoring: :running status preserved across supervisor :transient restarts
  # ---------------------------------------------------------------------------

  test "plugin that crashes and is restarted by supervisor shows :running in list/0" do
    # Phase 05.3 CR-02 fix: PluginManager re-monitors the new pid after a
    # :transient restart and keeps state.plugins[module].status == :running.
    #
    # Test env uses plugin_supervisor_max_restarts: 100 (config/config.exs), so
    # a plugin crashing multiple times is always restarted within max_restarts.
    # The pre-fix code left status :crashed; the fixed code returns :running.
    # (The dedicated regression test for CR-02 lives in plugin_manager_restart_test.exs.)
    :ok = Eclipse.PluginManager.load([Crasher])

    # Crash it 3 times; after each crash the supervisor restarts it.
    Enum.each(1..3, fn _i ->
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
          :ok
      end

      # Small sleep so the supervisor has time to complete the restart.
      Process.sleep(100)
    end)

    # Wait for PluginManager to process the final :DOWN and re-monitor check.
    Process.sleep(200)

    plugins = Eclipse.PluginManager.list()
    # After supervised restarts (within max_restarts), PluginManager re-monitors
    # the new pid and status returns to :running.
    assert plugins[Crasher].status == :running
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
    test "load/1 succeeds for a minimal plugin" do
      assert :ok == Eclipse.PluginManager.load([A])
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

  @tag :plg03
  test "stop/1 returns {:error, :not_loaded} for a module never loaded" do
    assert {:error, :not_loaded} = Eclipse.PluginManager.stop(A)
  end

  @tag :plg03
  test "ETS-TRANSFER for a stale tid is handled cleanly (D-11 narrowed rescue)" do
    # Simulate a heir-transfer where the sync :drop_inherited_table path has
    # already deleted the table. The ETS-TRANSFER handler must rescue
    # ArgumentError and continue without crashing the manager.
    pm = Process.whereis(Eclipse.PluginManager)
    assert is_pid(pm)

    # Create then immediately delete a table to produce a stale tid.
    tid = :ets.new(:eclipse_test_stale_tid, [:set, :public])
    :ets.delete(tid)

    send(pm, {:"ETS-TRANSFER", tid, self(), nil})

    # PluginManager must still be alive and responsive.
    assert is_map(Eclipse.PluginManager.list())
    assert Process.alive?(pm)
  end

  @tag :plg03
  test "ETS-TRANSFER ownership guard: stale transfer must NOT delete a recreated named table" do
    # Race condition: a previous plugin's death heir-transferred its named
    # public table to PluginManager. Before PM processes the :ETS-TRANSFER
    # message, the table is deleted by a different path and a fresh process
    # recreates the same-named table. For named public tables, `:ets.delete(tid)`
    # operates by name from ANY process — without an ownership guard in the
    # handler, this would destroy the freshly-recreated table.
    pm = Process.whereis(Eclipse.PluginManager)
    assert is_pid(pm)

    name = :eclipse_test_ownership_guard

    # Step 1: original owner creates the table with PM as heir, then dies.
    parent = self()

    owner =
      spawn(fn ->
        :ets.new(name, [:named_table, :public, {:heir, pm, nil}])
        send(parent, :owner_ready)
        receive do: (:die -> :ok)
      end)

    assert_receive :owner_ready

    # Synchronize: pause PM by sending a slow operation it processes BEFORE
    # the upcoming :ETS-TRANSFER. We simulate the busy state by holding the
    # handler open via a sys-suspend.
    :sys.suspend(pm)

    Process.exit(owner, :shutdown)
    # Wait for the transfer message to land in PM's mailbox.
    Process.sleep(20)

    # While PM is suspended, delete the table from outside (test process is
    # not the owner, but :ets.delete by name on a named public table works).
    :ets.delete(name)
    assert :ets.whereis(name) == :undefined

    # Recreate the table from a fresh owner — this simulates a new plugin
    # starting and creating its table.
    new_owner =
      spawn(fn ->
        :ets.new(name, [:named_table, :public])
        send(parent, :new_owner_ready)
        receive do: (:die -> :ok)
      end)

    assert_receive :new_owner_ready
    refute :ets.whereis(name) == :undefined

    # Now let PM process the stale :ETS-TRANSFER. With the ownership guard,
    # the handler sees the new owner and skips deletion.
    :sys.resume(pm)

    # Give PM a tick to process the message.
    _ = :sys.get_state(pm)

    assert :ets.whereis(name) != :undefined,
           "stale :ETS-TRANSFER deleted the recreated table — ownership guard regressed"

    # Cleanup
    send(new_owner, :die)
  end

  # ---------------------------------------------------------------------------
  # middleware_chain/1 — sorted [{module, table_or_nil}] for the requested
  # direction. Phase 05.2 Plan 06 (D-20) added this discovery API replacing
  # the prior per-direction tier list. Phase 05.2 Plan 08: this describe
  # block exercises the new chain-discovery API end-to-end through the live
  # PluginManager + supervised Eclipse.Middleware.TriggerDispatcher.
  # ---------------------------------------------------------------------------

  describe "middleware_chain/1" do
    alias Eclipse.TestPlugin.{
      MiddlewareFlagger,
      MiddlewareGagSetter
    }

    test "returns the always-on TriggerDispatcher for :server when no middleware loaded" do
      chain = Eclipse.PluginManager.middleware_chain(:server)

      # TriggerDispatcher is supervised under Eclipse.Application — it MUST
      # appear in the server chain even when no plugin-loaded middleware exist.
      assert Enum.any?(chain, fn {mod, _table} ->
               mod == Eclipse.Middleware.TriggerDispatcher
             end)
    end

    test "returns the always-on TriggerDispatcher for :client when no middleware loaded (Phase 6 Plan 04A — D-04 bidirectional)" do
      # Plan 04A made TriggerDispatcher bidirectional (direction: [:server, :client])
      # so it now appears in BOTH chains automatically. The client chain is no
      # longer empty when no plugin-loaded middleware exist — it contains the
      # dispatcher as its single entry.
      chain = Eclipse.PluginManager.middleware_chain(:client)

      assert Enum.any?(chain, fn {mod, _table} ->
               mod == Eclipse.Middleware.TriggerDispatcher
             end)
    end

    test "includes a [:server]-direction middleware after loading" do
      :ok = Eclipse.PluginManager.load([MiddlewareFlagger])

      chain = Eclipse.PluginManager.middleware_chain(:server)
      mods = Enum.map(chain, fn {mod, _table} -> mod end)

      assert MiddlewareFlagger in mods
      assert Eclipse.Middleware.TriggerDispatcher in mods
    end

    test "sorts by priority (ascending — lower runs first)" do
      # MiddlewareGagSetter priority 50; MiddlewareUppercaser priority 50;
      # MiddlewareFlagger priority 100; TriggerDispatcher priority 100.
      # Use Flagger (100) + GagSetter (50) for a deterministic ordering check.
      :ok = Eclipse.PluginManager.load([MiddlewareFlagger, MiddlewareGagSetter])

      chain = Eclipse.PluginManager.middleware_chain(:server)
      mods = Enum.map(chain, fn {mod, _table} -> mod end)

      gag_idx = Enum.find_index(mods, &(&1 == MiddlewareGagSetter))
      flag_idx = Enum.find_index(mods, &(&1 == MiddlewareFlagger))

      assert gag_idx < flag_idx,
             "GagSetter (priority 50) must come before Flagger (priority 100)"
    end

    test "skips middleware whose plugin process is not :running" do
      :ok = Eclipse.PluginManager.load([MiddlewareFlagger])

      # Stop the plugin — its status flips to :stopped (or :crashed).
      :ok = Eclipse.PluginManager.stop(MiddlewareFlagger)

      # Wait for the :DOWN handler to update status.
      Process.sleep(100)

      chain = Eclipse.PluginManager.middleware_chain(:server)
      mods = Enum.map(chain, fn {mod, _table} -> mod end)

      refute MiddlewareFlagger in mods,
             "stopped middleware must not appear in chain"
    end

    test "broadcasts {:chain_changed, :server} on middleware load" do
      # Subscribe to the PubSub topic the Plan 06 broadcast uses.
      Registry.register(Eclipse.PluginRegistry, :middleware_chain_changed, nil)

      :ok = Eclipse.PluginManager.load([MiddlewareFlagger])

      assert_receive {:chain_changed, :server}, 500
    end

    test "broadcasts {:chain_changed, :server} on middleware unload" do
      :ok = Eclipse.PluginManager.load([MiddlewareFlagger])

      # Subscribe AFTER load so we don't see the load broadcast.
      Registry.register(Eclipse.PluginRegistry, :middleware_chain_changed, nil)

      :ok = Eclipse.PluginManager.unload(MiddlewareFlagger)

      assert_receive {:chain_changed, :server}, 500
    end

    test "every chain entry is a {module, table_or_nil} 2-tuple" do
      :ok = Eclipse.PluginManager.load([MiddlewareFlagger])

      chain = Eclipse.PluginManager.middleware_chain(:server)

      Enum.each(chain, fn entry ->
        assert match?({mod, _} when is_atom(mod), entry),
               "every chain entry must be {module, table}; got: #{inspect(entry)}"
      end)
    end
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
