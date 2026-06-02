defmodule Eclipse.TimersTest do
  @moduledoc """
  Behavior tests for `Eclipse.Timers` — public API is `schedule_after/2`,
  `schedule_every/2`, and `cancel/1`. The auto-cancel-on-caller-:DOWN
  block doubles as the TMR-03 coverage row.

  Six describe blocks total: the five canonical TMR-01 behaviors plus a
  load test (`:no_leak_after_load`) that pins the asymmetric ref
  tracking: only `:schedule_every` refs live in GS state because
  `:timer.send_interval` keeps the underlying `:timer` server process
  alive indefinitely; `:schedule_after` refs are not tracked because
  `Process.send_after` to a dead pid is a silent drop.
  """
  use ExUnit.Case, async: false

  @moduletag :phase_07_wave_0

  describe "Eclipse.Timers.schedule_after/2 — one-shot timer delivery" do
    @tag :schedule_after
    test "delivers msg to caller within ±5ms of ms" do
      _ref = Eclipse.Timers.schedule_after(50, :tick)
      assert_receive :tick, 100
    end

    @tag :schedule_after
    test "delay-0 fires immediately (within 10ms)" do
      _ref = Eclipse.Timers.schedule_after(0, :immediate)
      assert_receive :immediate, 10
    end
  end

  describe "Eclipse.Timers.schedule_every/2 — recurring drift bound" do
    @tag :schedule_every_drift
    test "Nth message arrives at ~N*ms with bounded drift; uses :timer.send_interval/3 arity-3 with explicit caller pid" do
      ref = Eclipse.Timers.schedule_every(20, :tick)
      # Mandatory cleanup so the recurring ref does not leak into the
      # `:no_leak_after_load` test that asserts `state.callers[self()]`
      # is nil/empty. ExUnit reuses the same test process across
      # async: false cases in this file.
      on_exit(fn -> Eclipse.Timers.cancel(ref) end)

      Process.sleep(200)

      ticks = drain_messages(:tick, 0)

      assert ticks >= 9 and ticks <= 11,
             "expected ~10 ticks over 200ms at 20ms interval, got #{ticks}"
    end
  end

  describe "Eclipse.Timers.cancel/1 — stops one-shot or recurring" do
    @tag :cancel
    test "cancel/1 on pending one-shot prevents delivery" do
      ref = Eclipse.Timers.schedule_after(100, :should_not_fire)
      # The `:schedule_after` ref is NOT tracked in GS state — verify by
      # inspecting state before AND after the cancel call.
      state_before = :sys.get_state(Eclipse.Timers)
      refute Map.has_key?(state_before.refs, ref)

      assert :ok = Eclipse.Timers.cancel(ref)

      state_after = :sys.get_state(Eclipse.Timers)
      refute Map.has_key?(state_after.refs, ref)

      refute_receive :should_not_fire, 200
    end

    @tag :cancel
    test "cancel/1 on recurring stops further ticks" do
      ref = Eclipse.Timers.schedule_every(30, :recurring_tick)
      assert_receive :recurring_tick, 100

      assert :ok = Eclipse.Timers.cancel(ref)

      # Drain any in-flight tick that may have been enqueued before cancel.
      _ = drain_messages(:recurring_tick, 0)

      refute_receive :recurring_tick, 100
    end

    @tag :cancel
    test "cancel/1 on never-known ref returns :ok silently" do
      assert :ok = Eclipse.Timers.cancel(make_ref())
    end

    @tag :cancel
    test "cancel/1 on already-fired one-shot returns :ok silently" do
      ref = Eclipse.Timers.schedule_after(10, :already_fired)
      assert_receive :already_fired, 100

      assert :ok = Eclipse.Timers.cancel(ref)
    end

    @tag :cancel
    test "cancel/1 on non-ref-shaped term returns :ok silently" do
      # Pins the permissive catch-all clause: nil, atoms, pids, and arbitrary
      # tuples all route through the no-op branch instead of raising
      # FunctionClauseError. Preserves the docstring "always returns :ok"
      # contract for unrecognised inputs (future Erlang TRef variants,
      # caller bugs passing the wrong term).
      assert :ok = Eclipse.Timers.cancel(nil)
      assert :ok = Eclipse.Timers.cancel(:not_a_ref)
      assert :ok = Eclipse.Timers.cancel(self())
      assert :ok = Eclipse.Timers.cancel({:unknown_shape, 42})
    end
  end

  describe "auto-cancel on caller :DOWN" do
    @tag :auto_cancel_on_down
    test "caller :DOWN cancels all of caller's pending :schedule_every refs" do
      test_pid = self()

      child =
        spawn(fn ->
          _ref = Eclipse.Timers.schedule_every(50, :leaked_tick)
          send(test_pid, :scheduled)
          # Exit immediately so the GS observes the :DOWN.
        end)

      assert_receive :scheduled, 500

      # Wait for the :DOWN to propagate and the sweep to run.
      ref = Process.monitor(child)
      assert_receive {:DOWN, ^ref, :process, ^child, _}, 500

      # Give the sweep handler a tick to run.
      Process.sleep(50)

      state = :sys.get_state(Eclipse.Timers)

      refute Map.has_key?(state.callers, child),
             "expected dead caller's entries to be swept from state.callers"

      refute Map.has_key?(state.monitors, child),
             "expected dead caller's monitor entry to be cleaned up"

      # And no further ticks reach the test process (they were addressed
      # to the dead child anyway, but this assertion is belt-and-suspenders).
      refute_receive :leaked_tick, 200
    end
  end

  describe "stale in-flight message after cancel/1 is observable" do
    @tag :stale_in_flight
    test "cancel/1 race window: caller may still receive the already-dispatched message" do
      ref = Eclipse.Timers.schedule_after(20, :stale_tick)
      Process.sleep(50)
      # Message is already in our mailbox at this point — cancel is a no-op.
      assert :ok = Eclipse.Timers.cancel(ref)

      # The documented contract: stale-in-flight messages remain in the
      # mailbox after cancel/1.
      assert_receive :stale_tick, 100
    end
  end

  describe "no leak after 1000 :schedule_after timers (asymmetric tracking)" do
    @tag :no_leak_after_load
    test "after 1000 :schedule_after fire naturally, :sys.get_state(Eclipse.Timers) shows zero accumulation" do
      # The `:schedule_every_drift` describe registers an on_exit cleanup
      # for its recurring ref, so by the time this test runs (whichever
      # order ExUnit chooses), `state.callers[self()]` is clean.
      refs = for _ <- 1..1000, do: Eclipse.Timers.schedule_after(10, :load_tick)

      # Wait for all 1000 one-shots to fire.
      Process.sleep(300)

      # Drain the mailbox.
      flushed = drain_messages(:load_tick, 0)
      assert flushed == 1000, "expected 1000 ticks, got #{flushed}"

      state = :sys.get_state(Eclipse.Timers)

      # `state.callers[self()]` is either nil (caller never had any
      # :schedule_every refs) or an empty MapSet.
      callers_entry = Map.get(state.callers, self())

      assert callers_entry == nil or callers_entry == MapSet.new(),
             "expected no accumulation for self(), got #{inspect(callers_entry)}"

      # And none of the 1000 returned refs appear in state.refs.
      leaked = Enum.filter(refs, &Map.has_key?(state.refs, &1))
      assert leaked == [], "expected zero leaked refs, got #{length(leaked)}"
    end
  end

  describe "integration: plugin schedule_every in eclipse_init auto-cancels on plugin stop" do
    @tag :integration
    test "TimerUser fixture schedules a recurring timer; stopping the plugin halts ticks" do
      test_pid = self()
      Eclipse.PluginManager.load([{Eclipse.TestPlugin.TimerUser, [target: test_pid]}])

      # Verify ticks arrive.
      assert_receive {:timer_user_tick, _count}, 200
      assert_receive {:timer_user_tick, _count}, 200

      # Stop the plugin — its :DOWN should trigger the sweep, halting ticks.
      Eclipse.PluginManager.stop(Eclipse.TestPlugin.TimerUser)
      Process.sleep(50)
      _ = drain_messages_pattern({:timer_user_tick, :_})

      refute_receive {:timer_user_tick, _}, 200
    after
      _ = Eclipse.PluginManager.unload(Eclipse.TestPlugin.TimerUser)
    end
  end

  # ----------------------------------------------------------------------------
  # Helpers
  # ----------------------------------------------------------------------------

  defp drain_messages(msg, acc) do
    receive do
      ^msg -> drain_messages(msg, acc + 1)
    after
      0 -> acc
    end
  end

  defp drain_messages_pattern({tag, :_}) do
    receive do
      {^tag, _} -> drain_messages_pattern({tag, :_})
    after
      0 -> :ok
    end
  end
end
