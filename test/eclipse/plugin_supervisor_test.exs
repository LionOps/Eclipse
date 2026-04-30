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
      {:ok, _pid} = Eclipse.PluginSupervisor.start_plugin(Eclipse.TestPlugin.A, [])
      entries = Registry.lookup(Eclipse.PluginRegistry, Eclipse.TestPlugin.A)
      assert entries != []
      [{registered_pid, _value}] = entries
      assert Process.alive?(registered_pid)
    end

    test "can start multiple different plugin modules" do
      assert {:ok, pid_a} = Eclipse.PluginSupervisor.start_plugin(Eclipse.TestPlugin.A, [])
      assert {:ok, pid_b} = Eclipse.PluginSupervisor.start_plugin(Eclipse.TestPlugin.B, [])
      assert Process.alive?(pid_a)
      assert Process.alive?(pid_b)
      assert pid_a != pid_b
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

      # Monitor BEFORE stopping — terminate_child is synchronous, so monitoring
      # after stop races against an already-dead pid.
      ref = Process.monitor(pid)

      # Stop cleanly via supervisor (normal shutdown)
      :ok = Eclipse.PluginSupervisor.stop_plugin(Eclipse.TestPlugin.A)

      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000

      # Wait a bit — :transient means it should NOT restart on normal exit
      Process.sleep(100)

      # Plugin should not be running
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
