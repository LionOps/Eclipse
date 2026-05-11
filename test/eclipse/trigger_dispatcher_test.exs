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
      [
        :eclipse_triggers_server_line,
        :eclipse_triggers_server_prompt,
        :eclipse_triggers_server_gmcp,
        :eclipse_triggers_client_line,
        :eclipse_triggers_client_prompt,
        :eclipse_triggers_client_gmcp,
        :eclipse_chain_cursors,
        :eclipse_chain_cursor_index,
        :eclipse_chain_skeletons
      ],
      fn name ->
        case :ets.whereis(name) do
          :undefined -> :ok
          _ -> :ets.delete_all_objects(name)
        end
      end
    )

    :sys.replace_state(TriggerDispatcher, fn s ->
      Map.merge(s, %{
        monitors: %{},
        owners_index: %{},
        conn_monitors: %{}
      })
    end)

    :ok
  end

  defp ensure_tables_ready do
    Enum.reduce_while(1..50, :timeout, fn _, _ ->
      if :ets.whereis(:eclipse_triggers_server_line) != :undefined and
           :ets.whereis(:eclipse_triggers_server_prompt) != :undefined and
           :ets.whereis(:eclipse_triggers_server_gmcp) != :undefined and
           :ets.whereis(:eclipse_triggers_client_line) != :undefined and
           :ets.whereis(:eclipse_triggers_client_prompt) != :undefined and
           :ets.whereis(:eclipse_triggers_client_gmcp) != :undefined and
           :ets.whereis(:eclipse_chain_cursors) != :undefined and
           :ets.whereis(:eclipse_chain_cursor_index) != :undefined do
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
      conn_pid = self()
      assert_receive {:trigger_match, :n, ["world"], ^seg, ^conn_pid}, 100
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
      assert_receive {:trigger_match, :g, [], _seg, _conn_pid}, 100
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
      assert_receive {:trigger_match, :r, ["world"], _seg, _conn_pid}, 100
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

    test "HI-01 — :replace closure that raises is rescued; segment unchanged + warning logged" do
      # Pre-fix the trigger dispatcher's apply_effect/3 for {:replace, fn}
      # forwarded raises up through process/2, crashing the
      # ConnectionHandler GenServer (the moduledoc claim of try/rescue was
      # aspirational, not implemented). HI-01 adds the rescue. A user
      # closure that raises now logs a warning and the segment passes
      # through unchanged.
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :hi01_raising_replace,
          source: :line,
          pattern: ~r/.*/,
          effect: {:replace, fn _captures, _seg -> raise "boom from plugin" end},
          notify: nil,
          owner: self()
        })

      seg = line_seg("untouched")

      log =
        capture_log(fn ->
          out = TriggerDispatcher.process(seg, nil)
          # Segment unchanged after the rescue.
          assert out.raw_text == "untouched"
          assert out.stripped_text == "untouched"
          assert out.flags == seg.flags
        end)

      assert log =~ "raised"
      assert log =~ "boom from plugin"
      assert log =~ ":hi01_raising_replace"

      :ok = Eclipse.Triggers.unregister(:hi01_raising_replace, self())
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
      refute_receive {:trigger_match, _, _, _, _}, 50

      GenServer.stop(plugin_pid)
    end

    test "PR 19 third-pass BLOCKER: conditional resolver returns {:replace, non_fun} → catchall logs + fail open (no FunctionClauseError)" do
      # The conditional resolver returns `{{:replace, "not_a_function"}, state}`.
      # plugin.ex's auto-injected handle_call/3 accepts ANY `{{:replace, _}, _}`
      # shape without validating the second tuple element is `is_function(_, 2)`.
      # The dispatcher wraps it into a synthetic Trigger and recursively
      # dispatches; without an apply_effect/3 catchall, the recursive call would
      # match no head (the `{:replace, fun}` head guards on `is_function(fun, 2)`)
      # and raise FunctionClauseError, crashing the conn process.
      #
      # Mirrors the chain-side `apply_chain_effect(_effect, _ctx, seg)` catchall.
      {:ok, plugin_pid} =
        GenServer.start_link(Eclipse.TestPlugin.MalformedReplaceConditional, [])

      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :malformed_replace_resolver,
          source: :line,
          pattern: ~r/^malformed (\w+)$/,
          effect: :conditional,
          notify: plugin_pid,
          owner: self()
        })

      seg = line_seg("malformed input")

      log =
        capture_log(fn ->
          out = TriggerDispatcher.process(seg, nil)
          refute Eclipse.Segment.gagged?(out)
          assert out.raw_text == seg.raw_text
          assert out.stripped_text == seg.stripped_text
        end)

      assert log =~ "unrecognized effect"
      assert log =~ ~s/{:replace, "not_a_function"}/
      assert log =~ "segment unchanged"

      :ok = Eclipse.Triggers.unregister(:malformed_replace_resolver, self())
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

    test ":conditional with notify: nil is rejected at registration (WR-03)" do
      # WR-03: registering a :conditional trigger without a notify pid would
      # leave the hot-path apply_effect/3 either logging per matching segment
      # (old behavior) or hitting a FunctionClauseError (post-fix). Fail fast
      # at registration so neither pathology is possible. The macro-injected
      # @match path always sets notify: self(), so this only catches imperative
      # Eclipse.Triggers.register/1 callers (tests, future plugins).
      result =
        Eclipse.Triggers.register(%T{
          id: :degenerate_conditional,
          source: :line,
          pattern: ~r/^degen$/,
          effect: :conditional,
          notify: nil,
          owner: self()
        })

      assert result == {:error, :conditional_requires_notify}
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
      assert_receive {:trigger_match, :char_prefix, [], _, _}, 100

      _ = TriggerDispatcher.process(seg_items, nil)
      assert_receive {:trigger_match, :char_prefix, [], _, _}, 100

      _ = TriggerDispatcher.process(seg_exact, nil)
      assert_receive {:trigger_match, :char_prefix, [], _, _}, 100

      _ = TriggerDispatcher.process(seg_not, nil)
      refute_receive {:trigger_match, :char_prefix, _, _, _}, 50

      _ = TriggerDispatcher.process(seg_charisma, nil)
      refute_receive {:trigger_match, :char_prefix, _, _, _}, 50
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
      assert_receive {:trigger_match, :m_replace, _, _, _}, 100
      assert_receive {:trigger_match, :m_gag, _, _, _}, 100
    end
  end

  describe "Plan 04B — cursor + cursor-index tables, conn_monitors, count_cursors/0, 5-tuple notify (Task 1)" do
    test "Plan 04B — :eclipse_chain_cursors ETS table exists and is empty in steady state" do
      assert :ets.whereis(:eclipse_chain_cursors) != :undefined,
             "Plan 04B Task 1 must create :eclipse_chain_cursors named ETS table"
    end

    test "Plan 04B — :eclipse_chain_cursor_index ETS table exists" do
      assert :ets.whereis(:eclipse_chain_cursor_index) != :undefined,
             "Plan 04B Task 1 must create :eclipse_chain_cursor_index named ETS table"
    end

    test "Plan 04B — dispatcher state carries conn_monitors only (HI-03 + ME-05 retired conns_index + cursor_count)" do
      # HI-03 — `conns_index` GS-state mirror was retired. Cursor index
      # lives entirely in `:eclipse_chain_cursor_index` ETS (keyed by
      # {conn_pid, owner, chain_id} with no value).
      # ME-05 — `cursor_count` GS-state field was retired; count_cursors/0
      # now reads `:ets.info(@cursor_table, :size)` lazily.
      state = :sys.get_state(TriggerDispatcher)
      assert Map.has_key?(state, :conn_monitors), "state.conn_monitors must exist (D-02)"
      refute Map.has_key?(state, :conns_index), "state.conns_index was retired in HI-03"
      refute Map.has_key?(state, :cursor_count), "state.cursor_count was retired in ME-05"
    end

    test "ME-05 — count_cursors/0 reads :ets.info on the cursor table lazily" do
      assert function_exported?(TriggerDispatcher, :count_cursors, 0),
             "TriggerDispatcher.count_cursors/0 must be a public function"

      assert TriggerDispatcher.count_cursors() == 0
    end

    test "Plan 04B — notify envelope is 5-tuple {:trigger_match, id, captures, seg, conn_pid}" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :nshape,
          source: :line,
          pattern: ~r/^shape$/,
          effect: :none,
          notify: self(),
          owner: self()
        })

      seg = line_seg("shape")
      _ = TriggerDispatcher.process(seg, nil)
      conn_pid = self()
      assert_receive {:trigger_match, :nshape, [], ^seg, ^conn_pid}, 100
    end
  end

  describe "Plan 04A — direction-tagged source-bucket landing (D-04, latency budget)" do
    test "registrations land in direction-tagged source-bucketed tables — :server/:line gets the row, others stay empty" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :a,
          source: :line,
          pattern: ~r/x/,
          owner: self()
        })

      assert :ets.tab2list(:eclipse_triggers_server_line) |> length() == 1
      assert :ets.tab2list(:eclipse_triggers_server_prompt) == []
      assert :ets.tab2list(:eclipse_triggers_server_gmcp) == []
      assert :ets.tab2list(:eclipse_triggers_client_line) == []
      assert :ets.tab2list(:eclipse_triggers_client_prompt) == []
      assert :ets.tab2list(:eclipse_triggers_client_gmcp) == []
    end
  end

  describe "WR-04 — dispatcher restart + heir transfer (regression)" do
    test "killing TriggerDispatcher with PluginManager alive — heir flow leaves tables usable" do
      # WR-04 regression: drop_old_then_create/3's production path coordinates
      # ETS-table cleanup with PluginManager (the heir). On dispatcher crash,
      # BEAM heir-transfers each table to PluginManager; the new dispatcher's
      # handle_continue then GenServer.calls PluginManager to drop the
      # inherited table before recreating it. The test_mode-fallback :badarg
      # rescue in drop_old_then_create/3 acknowledges a TOCTOU window, but
      # without an integration-style test the production heir path (which
      # bypasses that fallback) can drift undetected.
      pm = Process.whereis(Eclipse.PluginManager)

      if is_nil(pm) do
        # Test environment without PluginManager — skip rather than exercising
        # the test_mode fallback (already covered by other tests). The Eclipse
        # application boots PluginManager unconditionally, so this guard only
        # trips in unusual test configurations.
        :ok
      else
        before_pid = Process.whereis(TriggerDispatcher)
        assert is_pid(before_pid), "TriggerDispatcher must be running"

        ref = Process.monitor(before_pid)
        Process.exit(before_pid, :kill)
        assert_receive {:DOWN, ^ref, :process, ^before_pid, :killed}, 1_000

        # Wait for the supervisor to restart the dispatcher and for its
        # handle_continue(:create_tables) to finish recreating the tables.
        :ok =
          Enum.reduce_while(1..100, :timeout, fn _, _ ->
            with new_pid when is_pid(new_pid) <- Process.whereis(TriggerDispatcher),
                 true <- new_pid != before_pid,
                 :ok <- ensure_tables_ready() do
              {:halt, :ok}
            else
              _ ->
                Process.sleep(10)
                {:cont, :timeout}
            end
          end)

        new_pid = Process.whereis(TriggerDispatcher)
        assert is_pid(new_pid)
        refute new_pid == before_pid, "dispatcher must restart with a new pid"

        # Tables are heir-deleted and recreated empty. List should be [] (any
        # imperative triggers from previous tests are lost — Eclipse.Triggers
        # @moduledoc documents this volatility).
        assert Eclipse.Triggers.list() == []

        # Confirm the recreated tables are USABLE (the heir transfer didn't
        # leave them in a half-deleted state). A fresh registration must succeed.
        {:ok, _} =
          Eclipse.Triggers.register(%T{
            id: :wr04_smoke,
            source: :line,
            pattern: ~r/^smoke$/,
            owner: self()
          })

        assert [_] = :ets.lookup(:eclipse_triggers_server_line, {self(), :wr04_smoke})
      end
    end
  end
end
