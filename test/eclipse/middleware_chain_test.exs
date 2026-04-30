defmodule Eclipse.MiddlewareChainTest do
  @moduledoc """
  Phase 05.2 integration-test scaffold for **Req. 4** (middleware substrate)
  and **Req. 6** (gag becomes a flag, not a halt).

  Implemented by Plan 03 — was `@tag :pending` in Plan 01.
  """
  use ExUnit.Case, async: false
  @moduletag :middleware_chain

  alias Eclipse.Middleware.Chain
  alias Eclipse.Segment

  alias Eclipse.TestPlugin.{
    MiddlewareBadReturn,
    MiddlewareCrasher,
    MiddlewareFlagger,
    MiddlewareGagSetter,
    MiddlewareNoTable,
    MiddlewareRecorder,
    MiddlewareThrower,
    MiddlewareUppercaser
  }

  setup do
    # Some tests register :test_middleware_recorder_target to receive Recorder pings.
    # Ensure no leftover registration from a prior test crashes Process.register/2.
    if Process.whereis(:test_middleware_recorder_target) do
      Process.unregister(:test_middleware_recorder_target)
    end

    :ok
  end

  describe "empty chain identity" do
    test "empty chain returns segment unchanged (Pitfall 10 — :client direction symmetry)" do
      seg = Segment.line("hello", "hello")
      assert Chain.run([], seg) == seg
    end
  end

  describe "Req. 4 — single-stage flag set propagates" do
    test "MiddlewareFlagger sets :flagged on the segment and returns it" do
      seg = Segment.line("hello", "hello")
      result = Chain.run([{MiddlewareFlagger, nil}], seg)
      assert MapSet.member?(result.flags, :flagged)
    end
  end

  describe "Req. 6 — :gag is a flag, not a halt (Pitfall 4)" do
    @tag :gag_flag_propagation
    test "stage A sets :gag → stage B still runs AND observes :gag in segment.flags" do
      Process.register(self(), :test_middleware_recorder_target)
      seg = Segment.line("hello", "hello")

      _result =
        Chain.run([{MiddlewareGagSetter, nil}, {MiddlewareRecorder, nil}], seg)

      assert_receive {:recorded, %Segment{flags: flags}}, 500
      assert MapSet.member?(flags, :gag), "Req. 6: B must observe :gag set by A"
    end
  end

  describe "Req. 4 — middleware that raises is logged + segment passes through unchanged" do
    test "Crasher raises; Recorder still receives original segment; chain returns original" do
      Process.register(self(), :test_middleware_recorder_target)
      seg = Segment.line("hello", "hello")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          result = Chain.run([{MiddlewareCrasher, nil}, {MiddlewareRecorder, nil}], seg)
          assert result == seg
        end)

      assert_receive {:recorded, ^seg}, 500
      assert log =~ "Eclipse.Middleware.Chain"
      assert log =~ "MiddlewareCrasher"
    end

    test "Thrower throws; chain catches via the `catch` arm; downstream still sees original" do
      Process.register(self(), :test_middleware_recorder_target)
      seg = Segment.line("hello", "hello")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          result = Chain.run([{MiddlewareThrower, nil}, {MiddlewareRecorder, nil}], seg)
          assert result == seg
        end)

      assert_receive {:recorded, ^seg}, 500
      assert log =~ "MiddlewareThrower"
      assert log =~ "deliberate_throw"
    end

    test "stage returning non-Segment is logged + original passes through (T-05.2-03-02)" do
      Process.register(self(), :test_middleware_recorder_target)
      seg = Segment.line("hello", "hello")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          result = Chain.run([{MiddlewareBadReturn, nil}, {MiddlewareRecorder, nil}], seg)
          # Downstream stages must see the ORIGINAL segment, not the bogus
          # return value — chain runner contract-violation guard.
          assert result == seg
        end)

      assert_receive {:recorded, ^seg}, 500
      assert log =~ "MiddlewareBadReturn"
      assert log =~ "non-Segment"
    end
  end

  describe "ordered execution by caller-supplied list (Req. 5 partial)" do
    test "two ordered middleware run in caller's list order on a single segment" do
      seg = Segment.line("hello", "hello")
      result = Chain.run([{MiddlewareUppercaser, nil}, {MiddlewareFlagger, nil}], seg)
      assert result.raw_text == "HELLO"
      assert result.stripped_text == "HELLO"
      assert MapSet.member?(result.flags, :flagged)
    end
  end

  describe "use Eclipse.Middleware default __eclipse_table__/0 (REVIEW REVISION — gemini Suggestion 1)" do
    test "middleware that does not override __eclipse_table__/0 returns nil" do
      assert MiddlewareNoTable.__eclipse_table__() == nil
    end

    test "MiddlewareNoTable.process/2 receives nil table and returns segment unchanged" do
      seg = Segment.line("hello", "hello")
      assert Chain.run([{MiddlewareNoTable, nil}], seg) == seg
    end
  end
end
