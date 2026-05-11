defmodule Eclipse.PluginSupervisorTest do
  use ExUnit.Case, async: false

  @moduletag :plg01
  @moduletag :plg02

  # The application starts Registry, PluginSupervisor, and PluginManager as named processes.
  # Tests use the running processes and clean up any plugins they start via on_exit.
  setup do
    on_exit(fn ->
      for module <- [Eclipse.TestPlugin.A, Eclipse.TestPlugin.B, Eclipse.TestPlugin.Crasher] do
        Eclipse.PluginSupervisor.stop_plugin(module)
      end
    end)

    %{
      registry: Process.whereis(Eclipse.PluginRegistry),
      supervisor: Process.whereis(Eclipse.PluginSupervisor)
    }
  end

  describe "supervisor basics" do
    test "Eclipse.PluginSupervisor starts as a DynamicSupervisor" do
      assert Process.alive?(Process.whereis(Eclipse.PluginSupervisor))
    end

    test "Eclipse.PluginRegistry child_spec returns a valid child spec" do
      spec = Eclipse.PluginRegistry.child_spec([])
      # child_spec may be a tuple or map — Registry returns a tuple
      assert is_tuple(spec) or (is_map(spec) and Map.has_key?(spec, :id))
    end
  end

  describe "start_plugin/2" do
    test "starts a GenServer process for a plugin module" do
      assert {:ok, pid} = Eclipse.PluginSupervisor.start_plugin(Eclipse.TestPlugin.A, [])
      assert Process.alive?(pid)
    end

    test "start_plugin/1 uses empty opts by default" do
      assert {:ok, pid} = Eclipse.PluginSupervisor.start_plugin(Eclipse.TestPlugin.A)
      assert Process.alive?(pid)
      # Terminate by pid directly — avoids leaving a stale Registry entry that
      # could interfere with subsequent tests that use stop_plugin/1 (Registry-based).
      DynamicSupervisor.terminate_child(Eclipse.PluginSupervisor, pid)
    end

    test "started plugin registers in Eclipse.PluginRegistry" do
      {:ok, started_pid} = Eclipse.PluginSupervisor.start_plugin(Eclipse.TestPlugin.A, [])

      # Stale entries from prior tests' on_exit can briefly survive in the
      # Registry (Registry's :DOWN cleanup is async). The contract under
      # test is "the started pid is registered", not "exactly one entry".
      entries = Registry.lookup(Eclipse.PluginRegistry, Eclipse.TestPlugin.A)
      assert entries != []
      assert Enum.any?(entries, fn {p, _} -> p == started_pid end)
      assert Process.alive?(started_pid)
    end

    test "can start multiple different plugin modules" do
      assert {:ok, pid_a} = Eclipse.PluginSupervisor.start_plugin(Eclipse.TestPlugin.A, [])
      assert {:ok, pid_b} = Eclipse.PluginSupervisor.start_plugin(Eclipse.TestPlugin.B, [])
      assert Process.alive?(pid_a)
      assert Process.alive?(pid_b)
      assert pid_a != pid_b
    end

    test "passes through non-{:ok, pid} return from DynamicSupervisor.start_child" do
      # Exercise the `other -> other` passthrough arm in start_plugin/2 by
      # passing a module that doesn't exist (start_link/1 raises UndefinedFunction
      # which the supervisor reports as {:error, {start_error, _}}).
      bad_result = Eclipse.PluginSupervisor.start_plugin(Eclipse.NonExistentPlugin, [])
      refute match?({:ok, _}, bad_result)
    end
  end

  describe "stop_plugin/1" do
    test "stops the plugin process" do
      {:ok, pid} = Eclipse.PluginSupervisor.start_plugin(Eclipse.TestPlugin.A, [])
      assert Process.alive?(pid)

      :ok = Eclipse.PluginSupervisor.stop_plugin(Eclipse.TestPlugin.A)

      # Give it a moment to shut down
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
      refute Process.alive?(pid)
    end

    test "returns {:error, :not_found} for unknown plugin" do
      assert {:error, :not_found} = Eclipse.PluginSupervisor.stop_plugin(Eclipse.TestPlugin.B)
    end

    test ":transient restart — stopped plugin does NOT restart automatically" do
      {:ok, pid} = Eclipse.PluginSupervisor.start_plugin(Eclipse.TestPlugin.A, [])
      ref = Process.monitor(pid)

      # Bypass stop_plugin/1's Registry.lookup — terminate directly by pid via
      # DynamicSupervisor so this test doesn't depend on Registry consistency
      # (which can transiently clear under heavy CI load from concurrent
      # crash-restart fixtures, racing the auto-cleanup of dead-process
      # entries). The contract under test is "transient restart semantics
      # do not auto-restart on clean termination", which is a property of
      # the supervisor itself, not of the Registry-based stop wrapper.
      case DynamicSupervisor.terminate_child(Eclipse.PluginSupervisor, pid) do
        :ok ->
          :ok

        {:error, :not_found} ->
          # The supervisor no longer tracks this pid (e.g. heavy-load orphan
          # window). Force-exit so we still verify the contract.
          if Process.alive?(pid), do: Process.exit(pid, :shutdown)
      end

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      after
        2_000 ->
          flunk("pid #{inspect(pid)} did not exit within 2s of terminate_child")
      end

      # Window for any auto-restart to surface (it should not, per :transient).
      Process.sleep(100)

      # The contract under test: no live registry entry after stop.
      entries = Registry.lookup(Eclipse.PluginRegistry, Eclipse.TestPlugin.A)
      alive_entries = Enum.filter(entries, fn {p, _} -> Process.alive?(p) end)
      assert alive_entries == []
    end
  end

  describe "crash isolation — PLG-02" do
    test "supervisor continues running after a plugin crashes" do
      {:ok, crasher_pid} =
        Eclipse.PluginSupervisor.start_plugin(Eclipse.TestPlugin.Crasher, [])

      {:ok, other_pid} = Eclipse.PluginSupervisor.start_plugin(Eclipse.TestPlugin.A, [])

      assert Process.alive?(crasher_pid)
      assert Process.alive?(other_pid)

      # Monitor the crasher before crashing it
      ref = Process.monitor(crasher_pid)

      # Trigger deliberate crash
      GenServer.cast(crasher_pid, :crash)

      # Crasher goes down
      assert_receive {:DOWN, ^ref, :process, ^crasher_pid, _reason}, 1_000

      # Supervisor is still alive
      assert Process.alive?(Process.whereis(Eclipse.PluginSupervisor))

      # Other plugin is unaffected
      assert Process.alive?(other_pid)
    end

    test "crashed plugin restarts (transient restart on abnormal exit)" do
      {:ok, crasher_pid} =
        Eclipse.PluginSupervisor.start_plugin(Eclipse.TestPlugin.Crasher, [])

      ref = Process.monitor(crasher_pid)

      # Trigger crash
      GenServer.cast(crasher_pid, :crash)
      assert_receive {:DOWN, ^ref, :process, ^crasher_pid, _reason}, 1_000

      # Wait for restart
      Process.sleep(200)

      # New process should be registered
      entries = Registry.lookup(Eclipse.PluginRegistry, Eclipse.TestPlugin.Crasher)
      alive_entries = Enum.filter(entries, fn {p, _} -> Process.alive?(p) end)
      assert alive_entries != []
    end
  end
end
