defmodule Eclipse.Middleware.TriggerDispatcherRestartTest do
  @moduledoc """
  Phase 05.3 CR-03 regression — when Eclipse.Middleware.TriggerDispatcher
  crashes, the BEAM heir-transfers each of :eclipse_triggers_line / _prompt /
  _gmcp to Eclipse.PluginManager. The supervisor then restarts the dispatcher;
  its handle_continue(:create_tables, _) must coordinate with PluginManager
  so it never calls :ets.delete(name) on a public table it does not own.

  On the unfixed code this test fails because:
    1. The new dispatcher's :ets.delete/1 on a non-owned :public :set table
       raises :badarg.
    2. The supervisor restarts; the cycle repeats.
    3. After max_restarts (~5 in 60s) the supervisor gives up and
       Process.whereis(Eclipse.Middleware.TriggerDispatcher) stays nil.
    4. Eclipse.Triggers.register/1 calls GenServer.call(Eclipse.Middleware.TriggerDispatcher, ...)
       which exits with :noproc.

  On the Plan 03-fixed code (D-08 sync coordination via
  GenServer.call(Eclipse.PluginManager, {:drop_inherited_table, name})), the
  new dispatcher comes up cleanly with empty tables and register/1 succeeds.
  """
  use ExUnit.Case, async: false

  alias Eclipse.Middleware.TriggerDispatcher

  @moduletag :unit
  @moduletag :cr03_regression

  test "CR-03: killed TriggerDispatcher restarts cleanly; post-restart Triggers.register/1 returns {:ok, _}" do
    original_pid = Process.whereis(TriggerDispatcher)

    assert is_pid(original_pid),
           "TriggerDispatcher must be supervised by Eclipse.Application — " <>
             "are you running under the test environment's full supervision tree?"

    ref = Process.monitor(original_pid)
    Process.exit(original_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^original_pid, :killed}, 2_000

    # Poll until a NEW pid is registered. On the unfixed code this either
    # never happens (supervisor exhausts max_restarts) or it happens but
    # subsequent register/1 calls fail because the new dispatcher's tables
    # are missing.
    new_pid = wait_for_new_dispatcher(original_pid)

    assert is_pid(new_pid),
           "supervisor failed to restart TriggerDispatcher within timeout — " <>
             "CR-03: heir/transfer race causes restart-loop exhaustion"

    assert new_pid != original_pid
    assert Process.alive?(new_pid)

    # Allow handle_continue(:create_tables, _) to complete — the dispatcher's
    # init/1 returns {:ok, state, {:continue, :create_tables}} so init returns
    # immediately, but the tables aren't ready until the continue runs. Use
    # :sys.get_state which serializes against the GenServer's mailbox.
    _state = :sys.get_state(new_pid)

    # The deliverable assertion: a fresh register call against the new
    # dispatcher succeeds. On the unfixed code one of these is true:
    #   * the new dispatcher crashed during handle_continue and Process.whereis
    #     returns nil (so GenServer.call exits with :noproc), OR
    #   * the tables don't exist (so :ets.insert_new in handle_call({:register, _})
    #     raises :badarg).
    trig = %Eclipse.Trigger{
      id: :cr03_regression_test,
      source: :line,
      pattern: ~r/cr03 regression marker/,
      effect: :none,
      notify: nil,
      owner: self()
    }

    assert {:ok, :cr03_regression_test} = Eclipse.Triggers.register(trig)
  end

  defp wait_for_new_dispatcher(old_pid, attempts \\ 200) do
    case Process.whereis(TriggerDispatcher) do
      pid when is_pid(pid) and pid != old_pid ->
        pid

      _ when attempts > 0 ->
        Process.sleep(10)
        wait_for_new_dispatcher(old_pid, attempts - 1)

      _ ->
        nil
    end
  end
end
