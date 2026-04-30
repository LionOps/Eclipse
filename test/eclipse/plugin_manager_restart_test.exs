defmodule Eclipse.PluginManagerRestartTest do
  @moduledoc """
  Phase 05.3 CR-02 regression — when Eclipse.PluginSupervisor :transient-restarts
  a crashed plugin, Eclipse.PluginManager must rediscover the new pid via
  Eclipse.PluginRegistry.lookup/2 and mark the plugin :running again.

  On the unfixed code the manager monitors only the original pid and leaves
  state.plugins[module].status = :crashed forever. The plugin reappears in
  Registry.lookup but middleware_chain/1 filters by :running and silently
  drops it.

  On the Plan 02-fixed code both assertions pass: the plugin status returns to
  :running and the manager has re-monitored the new pid.
  """
  use ExUnit.Case, async: false

  alias Eclipse.TestPlugin.Crasher

  @moduletag :unit
  @moduletag :cr02_regression

  setup do
    # Eclipse.PluginManager and Eclipse.PluginSupervisor are global singletons
    # started by the Eclipse.Application supervision tree (test env). We rely
    # on that — no manual start here.
    on_exit(fn ->
      _ = Eclipse.PluginManager.unload(Crasher)
    end)

    :ok
  end

  test "CR-02: PluginManager rediscovers a :transient-restarted plugin and marks it :running" do
    :ok = Eclipse.PluginManager.load([Crasher])

    [{original_pid, _}] = Registry.lookup(Eclipse.PluginRegistry, Crasher)
    assert Process.alive?(original_pid)
    assert Eclipse.PluginManager.list()[Crasher].status == :running

    # Crash once. :transient + the test-env max_restarts (set higher than
    # production via plugin_supervisor_max_restarts Application env) means
    # the supervisor restarts the plugin with a new pid.
    ref = Process.monitor(original_pid)
    GenServer.cast(original_pid, :crash)
    assert_receive {:DOWN, ^ref, :process, ^original_pid, _reason}, 2_000

    # Wait for the supervisor to restart the plugin. The new pid registers
    # in Eclipse.PluginRegistry from its init/1.
    new_pid =
      wait_for(fn ->
        case Registry.lookup(Eclipse.PluginRegistry, Crasher) do
          [{pid, _}] when is_pid(pid) and pid != original_pid -> pid
          _ -> nil
        end
      end)

    assert is_pid(new_pid)
    assert new_pid != original_pid
    assert Process.alive?(new_pid)

    # The deliverable assertion: PluginManager has rediscovered the new pid
    # and updated state.plugins[Crasher].status. On the unfixed code this
    # is :crashed; on the Plan 02-fixed code it is :running.
    #
    # Poll rather than read once — PluginManager's rediscovery runs on a
    # deferred `:check_plugin` timer (1ms initial delay, up to 20 × 5ms
    # retries) that fires AFTER the new pid is visible in PluginRegistry.
    # A single-shot read races the timer; wait_for synchronises on the
    # state we're actually asserting against.
    status =
      wait_for(fn ->
        case Eclipse.PluginManager.list()[Crasher] do
          %{status: :running} -> :running
          _ -> nil
        end
      end)

    assert status == :running,
           "expected :running after :transient restart; got " <>
             "#{inspect(Eclipse.PluginManager.list()[Crasher])} (CR-02: " <>
             "PluginManager monitors only the original pid and never " <>
             "re-monitors the supervisor's restart)"
  end

  # Poll a 0-arg fn at 10ms intervals up to ~1.5s; return the first non-nil
  # result. Simpler than depending on assert_receive for non-message events.
  defp wait_for(fun, attempts \\ 150) do
    case fun.() do
      nil when attempts > 0 ->
        Process.sleep(10)
        wait_for(fun, attempts - 1)

      nil ->
        nil

      result ->
        result
    end
  end
end
