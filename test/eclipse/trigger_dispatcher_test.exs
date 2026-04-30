defmodule Eclipse.TriggerDispatcherTest do
  @moduledoc """
  Phase 05.2 effects-matrix scaffold for **Req. 7** — the four effect modes
  (`:none`, `:gag`, `{:replace, fn}`, `:conditional`), GMCP prefix-match
  semantics (Pitfall 6 + REVIEW REVISION Concern #3 three-way regression),
  conditional 50ms timeout fail-open (D-21, D-22), and multi-match
  composition precedence (D-24).

  Plan 05 Task 2 flips these from `:pending` to GREEN.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Eclipse.Middleware.TriggerDispatcher
  alias Eclipse.Segment
  alias Eclipse.Trigger, as: T

  @moduletag :trigger_dispatcher

  setup do
    # Application supervisor already runs TriggerDispatcher in test env; just
    # reset state for isolation.
    :ok = ensure_tables_ready()

    Enum.each(
      [:eclipse_triggers_line, :eclipse_triggers_prompt, :eclipse_triggers_gmcp],
      fn name ->
        case :ets.whereis(name) do
          :undefined -> :ok
          _ -> :ets.delete_all_objects(name)
        end
      end
    )

    :sys.replace_state(TriggerDispatcher, fn s ->
      Map.merge(s, %{monitors: %{}, owners_index: %{}})
    end)

    :ok
  end

  defp ensure_tables_ready do
    Enum.reduce_while(1..50, :timeout, fn _, _ ->
      if :ets.whereis(:eclipse_triggers_line) != :undefined and
           :ets.whereis(:eclipse_triggers_prompt) != :undefined and
           :ets.whereis(:eclipse_triggers_gmcp) != :undefined do
        {:halt, :ok}
      else
        Process.sleep(10)
        {:cont, :timeout}
      end
    end)
  end

  defp line_seg(text) do
    Segment.line(text, text)
  end

  defp gmcp_seg(header, body) do
    Segment.gmcp(header, body)
  end

  describe "effect modes (Req. 7)" do
    test "effect: :none with notify pid → notification fires; segment unchanged" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :n,
          source: :line,
          pattern: ~r/^hello (\w+)$/,
          effect: :none,
          notify: self(),
          owner: self()
        })

      seg = line_seg("hello world")
      out = TriggerDispatcher.process(seg, nil)

      assert out == seg
      assert_receive {:trigger_match, :n, ["world"], ^seg}, 100
    end

    test "effect: :gag → :gag flag set on segment AND notification fires" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :g,
          source: :line,
          pattern: ~r/spam/,
          effect: :gag,
          notify: self(),
          owner: self()
        })

      seg = line_seg("this is spam")
      out = TriggerDispatcher.process(seg, nil)

      assert Eclipse.Segment.gagged?(out)
      assert_receive {:trigger_match, :g, [], _seg}, 100
    end

    test "effect: {:replace, fn} → segment text mutated AND notification fires" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :r,
          source: :line,
          pattern: ~r/hello (\w+)/,
          effect: {:replace, fn [name], _seg -> "HOWDY " <> String.upcase(name) end},
          notify: self(),
          owner: self()
        })

      seg = line_seg("hello world")
      out = TriggerDispatcher.process(seg, nil)

      assert out.raw_text == "HOWDY WORLD"
      assert out.stripped_text == "HOWDY WORLD"
      assert_receive {:trigger_match, :r, ["world"], _seg}, 100
    end

    test "Phase 05.3 WR-05 — :replace closure returning non-binary logs warning + segment unchanged" do
      # Plan 05 D-18 added a Logger.warning when {:replace, fun} returns a
      # non-binary value (previously the silent fallthrough left authors
      # with no debugging signal). This regression locks the new behavior:
      # the segment is unchanged AND the warning is emitted.
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :wr05_non_binary_replace,
          source: :line,
          pattern: ~r/.*/,
          effect: {:replace, fn _captures, _seg -> :not_a_string end},
          notify: nil,
          owner: self()
        })

      seg = line_seg("the original text")

      log =
        capture_log(fn ->
          out = TriggerDispatcher.process(seg, nil)
          # Segment must be unchanged — non-binary returns fall through.
          assert out.raw_text == "the original text"
          assert out.stripped_text == "the original text"
          assert out.flags == seg.flags
        end)

      assert log =~ "returned non-binary"
      assert log =~ ":wr05_non_binary_replace"

      # Cleanup so subsequent tests are not polluted.
      :ok = Eclipse.Triggers.unregister(:wr05_non_binary_replace, self())
    end

    test "effect: :conditional → sync GenServer.call to plugin returns {effect, state}; effect applied (D-09)" do
      Process.register(self(), :tdt_conditional_target)

      on_exit(fn ->
        if Process.whereis(:tdt_conditional_target) == self(),
          do: Process.unregister(:tdt_conditional_target)
      end)

      {:ok, plugin_pid} =
        GenServer.start_link(Eclipse.TestPlugin.ReactiveConditional,
          target: :tdt_conditional_target
        )

      # The plugin's macro-injected init/1 already registered its
      # @trigger via Eclipse.Triggers.register/1 — the dispatcher knows
      # about it. Patterns: ~r/take (\d+) damage/, effect: :conditional.

      seg_big = line_seg("you take 100 damage")
      out_big = TriggerDispatcher.process(seg_big, nil)
      # ReactiveConditional returns :gag for damage > 50.
      assert Eclipse.Segment.gagged?(out_big)
      assert_receive {:conditional_fired, :on_damage, 100, :gag}, 200
      # CR-01 D-02 regression: the conditional handler must run EXACTLY ONCE per
      # match. On the unfixed code the D-25 notify/3 cast in process/2 fires AFTER
      # apply_effect/3 already invoked the handler synchronously — the plugin's
      # macro-injected handle_info({:trigger_match, ...}) then runs the handler a
      # second time and re-sends {:conditional_fired, ...} to the target.
      refute_receive {:conditional_fired, :on_damage, 100, :gag}, 50

      seg_small = line_seg("you take 5 damage")
      out_small = TriggerDispatcher.process(seg_small, nil)
      refute Eclipse.Segment.gagged?(out_small)
      assert_receive {:conditional_fired, :on_damage, 5, :none}, 200
      refute_receive {:conditional_fired, :on_damage, 5, :none}, 50

      GenServer.stop(plugin_pid)
    end

    test "IN-03: conditional resolver returning {:replace, fun} — replacement applied; NO {:trigger_match, ...} notify sent (WR-04 suppression)" do
      # ConditionalReplacer returns {{:replace, fn -> "REPLACED" end}, state}
      # from its handle_call({:resolve_conditional, ...}) clause.
      # Expected: segment text is mutated to "REPLACED".
      # Expected: self() receives NO {:trigger_match, :on_replace, ...} message
      #   because :conditional triggers suppress async notification (WR-04,
      #   wrap_resolved_effect uses notify: nil).
      {:ok, plugin_pid} =
        GenServer.start_link(Eclipse.TestPlugin.ConditionalReplacer, [])

      seg = line_seg("replace me please")
      out = TriggerDispatcher.process(seg, nil)

      assert out.raw_text == "REPLACED"
      assert out.stripped_text == "REPLACED"

      # WR-04: NO notification must arrive — :conditional suppresses it.
      refute_receive {:trigger_match, _, _, _}, 50

      GenServer.stop(plugin_pid)
    end

    test "conditional resolver returns invalid shape → Logger.warning + fail open with segment unchanged (D-22)" do
      # BadShapeConditional returns `:not_an_effect_tuple` instead of {effect, state}.
      # Dispatcher's "other -> log + fail open" arm must:
      #   - log a :warning naming the bad return value
      #   - return the segment unchanged (no flags set, no replace applied)
      {:ok, plugin_pid} = GenServer.start_link(Eclipse.TestPlugin.BadShapeConditional, [])

      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :bad_shape_resolver,
          source: :line,
          pattern: ~r/^badshape (\w+)$/,
          effect: :conditional,
          notify: plugin_pid,
          owner: self()
        })

      seg = line_seg("badshape word")

      log =
        capture_log(fn ->
          out = TriggerDispatcher.process(seg, nil)
          refute Eclipse.Segment.gagged?(out)
          assert out.raw_text == seg.raw_text
        end)

      assert log =~ "conditional resolver returned"
      assert log =~ ":not_an_effect_tuple"
      assert log =~ "fail open"

      :ok = Eclipse.Triggers.unregister(:bad_shape_resolver, self())
      GenServer.stop(plugin_pid)
    end

    test "conditional resolver on dead pid → :exit non-timeout → Logger.warning + fail open (D-22)" do
      # Register with notify: dead_pid so GenServer.call hits :noproc, exercising
      # the dispatcher's `:exit, reason` catch arm (distinct from the timeout arm).
      dead_pid = spawn(fn -> :ok end)
      Process.sleep(20)
      refute Process.alive?(dead_pid)

      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :dead_pid_resolver,
          source: :line,
          pattern: ~r/^deadpid trigger$/,
          effect: :conditional,
          notify: dead_pid,
          owner: self()
        })

      seg = line_seg("deadpid trigger")

      log =
        capture_log(fn ->
          out = TriggerDispatcher.process(seg, nil)
          refute Eclipse.Segment.gagged?(out)
          assert out.raw_text == seg.raw_text
        end)

      assert log =~ "conditional resolver exit"
      assert log =~ "fail open"

      :ok = Eclipse.Triggers.unregister(:dead_pid_resolver, self())
    end

    test ":conditional with notify: nil → degenerate fallback logs + segment unchanged" do
      # Direct ETS write to bypass register/1 (which would normally guard nil).
      # The fallback apply_effect clause is only reachable via a hand-built
      # registration — so this is the only honest way to exercise it.
      :ets.insert(
        :eclipse_triggers_line,
        {{self(), :degenerate_conditional},
         %T{
           id: :degenerate_conditional,
           source: :line,
           pattern: ~r/^degen$/,
           effect: :conditional,
           notify: nil,
           owner: self()
         }}
      )

      seg = line_seg("degen")

      log =
        capture_log(fn ->
          out = TriggerDispatcher.process(seg, nil)
          refute Eclipse.Segment.gagged?(out)
          assert out.raw_text == seg.raw_text
        end)

      assert log =~ "registered without a notify pid"
      assert log =~ ":degenerate_conditional"

      :ets.delete(:eclipse_triggers_line, {self(), :degenerate_conditional})
    end

    test "conditional resolver does not respond → 50ms timeout + Logger.warning + fallback to :none (D-21, D-22)" do
      # Use the NonRespondingConditional fixture: handler sleeps 200ms which
      # exceeds the 50ms @conditional_timeout in TriggerDispatcher.
      {:ok, plugin_pid} = GenServer.start_link(Eclipse.TestPlugin.NonRespondingConditional, [])

      seg = line_seg("slow trigger inbound")

      log =
        capture_log(fn ->
          out = TriggerDispatcher.process(seg, nil)
          # Fail-open per D-22: the segment is unchanged (no :gag flag, no replace).
          refute Eclipse.Segment.gagged?(out)
          assert out.raw_text == seg.raw_text
        end)

      assert log =~ "timeout"
      assert log =~ "fail open"

      GenServer.stop(plugin_pid)
    end
  end

  describe "GMCP prefix-match (Pitfall 6 + REVIEW REVISION Concern #3)" do
    test "REVIEW REVISION — GMCP prefix-match three-way regression: 'Char' fires for Char.Vitals + Char.Items.List, NOT NotChar.X / Charisma.Foo (Pitfall 6)" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :char_prefix,
          source: :gmcp,
          pattern: "Char",
          effect: :none,
          notify: self(),
          owner: self()
        })

      seg_vitals = gmcp_seg("Char.Vitals", %{"hp" => 100})
      seg_items = gmcp_seg("Char.Items.List", %{"items" => []})
      seg_exact = gmcp_seg("Char", %{})
      seg_not = gmcp_seg("NotChar.X", %{})
      seg_charisma = gmcp_seg("Charisma.Foo", %{})

      _ = TriggerDispatcher.process(seg_vitals, nil)
      assert_receive {:trigger_match, :char_prefix, [], _}, 100

      _ = TriggerDispatcher.process(seg_items, nil)
      assert_receive {:trigger_match, :char_prefix, [], _}, 100

      _ = TriggerDispatcher.process(seg_exact, nil)
      assert_receive {:trigger_match, :char_prefix, [], _}, 100

      _ = TriggerDispatcher.process(seg_not, nil)
      refute_receive {:trigger_match, :char_prefix, _, _}, 50

      _ = TriggerDispatcher.process(seg_charisma, nil)
      refute_receive {:trigger_match, :char_prefix, _, _}, 50
    end
  end

  describe "multi-match composition (D-24)" do
    test "any :gag wins over any :replace" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :m_replace,
          source: :line,
          pattern: ~r/hi/,
          effect: {:replace, fn _, _ -> "REPLACED" end},
          notify: self(),
          owner: self()
        })

      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :m_gag,
          source: :line,
          pattern: ~r/hi/,
          effect: :gag,
          notify: self(),
          owner: self()
        })

      seg = line_seg("hi there")
      out = TriggerDispatcher.process(seg, nil)

      # :gag MUST win on flags regardless of registration order.
      assert Eclipse.Segment.gagged?(out)

      # Both notifications fire (D-25 cast immediately).
      assert_receive {:trigger_match, :m_replace, _, _}, 100
      assert_receive {:trigger_match, :m_gag, _, _}, 100
    end
  end

  describe "REVIEW REVISION — source-bucket landing (Concern #2 latency budget)" do
    test "registrations land in source-bucketed tables — :line bucket gets the row, others stay empty" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :a,
          source: :line,
          pattern: ~r/x/,
          owner: self()
        })

      assert :ets.tab2list(:eclipse_triggers_line) |> length() == 1
      assert :ets.tab2list(:eclipse_triggers_prompt) == []
      assert :ets.tab2list(:eclipse_triggers_gmcp) == []
    end
  end
end
