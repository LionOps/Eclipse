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

  # ==========================================================================
  # Phase 6.2 — RED test stubs for dispatcher hot-path gate, apply_effect/3
  # one-shot clauses with revert, and new GenServer messages.
  #
  # All describes are skipped until Plans 02-05 land the production code.
  # Skip pattern: @tag :skip above + @describetag :skip inside.
  #
  # IN-04 NOTE: the historical Wave 0 compilation constraint comment said
  # `:original_effect` and `:enabled` were not yet fields on %Eclipse.Trigger{}.
  # Those fields ARE now part of the struct (Plan 02). Tests below use
  # literal struct syntax directly; the Map.put workarounds have been
  # removed along with their credo suppressors.
  # Chain-marker maps are plain maps — no workaround needed for those.
  # ==========================================================================

  describe "Phase 6.2 — apply_trigger/4 enabled hot-path gate (Req 3)" do
    test "disabled Trigger receives matching segment — no {:trigger_match, ...} fired; acc unchanged (SPEC row 6)" do
      # Pre-arm: set enabled: false via direct ETS write
      t_disabled =
        %T{
          id: :gate01,
          source: :line,
          pattern: ~r/^gate01$/,
          owner: self(),
          notify: self(),
          enabled: false
        }

      :ets.insert(:eclipse_triggers_server_line, {{self(), :gate01}, t_disabled})

      seg = line_seg("gate01")
      out = TriggerDispatcher.process(seg, nil)

      # No notification fired and segment passes through unchanged
      refute_receive {:trigger_match, :gate01, _, _, _}, 50
      assert out == seg
    end

    test "enabled Trigger (default) receives matching segment — {:trigger_match, ...} fired (positive regression)" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :gate02,
          source: :line,
          pattern: ~r/^gate02$/,
          notify: self(),
          owner: self()
        })

      seg = line_seg("gate02")
      _out = TriggerDispatcher.process(seg, nil)

      conn_pid = self()
      assert_receive {:trigger_match, :gate02, [], ^seg, ^conn_pid}, 100
    end

    test "Trigger toggled disabled → enabled → disabled via direct ETS write respects current enabled state" do
      t = %T{id: :gate03, source: :line, pattern: ~r/^gate03$/, owner: self(), notify: self()}
      :ets.insert(:eclipse_triggers_server_line, {{self(), :gate03}, t})

      # Phase 1: enabled (default) — notification fires
      seg = line_seg("gate03")
      TriggerDispatcher.process(seg, nil)
      conn_pid = self()
      assert_receive {:trigger_match, :gate03, [], ^seg, ^conn_pid}, 100

      # Phase 2: disable via direct ETS write — no notification
      t_disabled = %{t | enabled: false}
      :ets.insert(:eclipse_triggers_server_line, {{self(), :gate03}, t_disabled})
      TriggerDispatcher.process(seg, nil)
      refute_receive {:trigger_match, :gate03, _, _, _}, 50

      # Phase 3: re-enable via direct ETS write — notification fires again
      t_enabled = %{t | enabled: true}
      :ets.insert(:eclipse_triggers_server_line, {{self(), :gate03}, t_enabled})
      TriggerDispatcher.process(seg, nil)
      assert_receive {:trigger_match, :gate03, [], ^seg, ^conn_pid}, 100
    end
  end

  describe "Phase 6.2 — apply_effect/3 :gag_once and {:replace_once, _} clauses with revert (Req 7)" do
    test ":gag_once — apply produces :gag flag AND ETS reverts to effect: :none, original_effect: nil (SPEC row 11)" do
      # Pre-arm row: trigger with effect: :gag_once, original_effect: :none
      t_armed = %Eclipse.Trigger{
        id: :ao01,
        source: :line,
        pattern: ~r/^ao01$/,
        owner: self(),
        notify: self(),
        effect: :gag_once,
        original_effect: :none
      }

      :ets.insert(:eclipse_triggers_server_line, {{self(), :ao01}, t_armed})

      seg = line_seg("ao01")
      out = TriggerDispatcher.process(seg, nil)

      assert Eclipse.Segment.gagged?(out)
      conn_pid = self()
      assert_receive {:trigger_match, :ao01, [], _, ^conn_pid}, 100

      # ETS reverts atomically
      [{_, reverted}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :ao01})
      assert reverted.effect == :none
      assert Map.get(reverted, :original_effect) == nil
    end

    test "{:replace_once, literal} — replacement applied AND ETS reverts to effect: :none, original_effect: nil (SPEC row 12 literal)" do
      t_armed = %T{
        id: :ao02,
        source: :line,
        pattern: ~r/^ao02$/,
        owner: self(),
        notify: self(),
        effect: {:replace_once, "REPLACED"},
        original_effect: :none
      }

      :ets.insert(:eclipse_triggers_server_line, {{self(), :ao02}, t_armed})

      seg = line_seg("ao02")
      out = TriggerDispatcher.process(seg, nil)

      assert out.raw_text == "REPLACED"
      assert out.stripped_text == "REPLACED"

      [{_, reverted}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :ao02})
      assert reverted.effect == :none
      assert Map.get(reverted, :original_effect) == nil
    end

    test "{:replace_once, closure} — closure runs, replacement applied, ETS reverts (SPEC row 12 closure)" do
      closure = fn _captures, seg -> seg.raw_text <> "!" end

      t_armed = %T{
        id: :ao03,
        source: :line,
        pattern: ~r/^ao03$/,
        owner: self(),
        notify: self(),
        effect: {:replace_once, closure},
        original_effect: :none
      }

      :ets.insert(:eclipse_triggers_server_line, {{self(), :ao03}, t_armed})

      seg = line_seg("ao03")
      out = TriggerDispatcher.process(seg, nil)

      assert out.raw_text == "ao03!"

      [{_, reverted}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :ao03})
      assert reverted.effect == :none
      assert Map.get(reverted, :original_effect) == nil
    end

    test "gag_once with original_effect: {:replace, fn} — ETS reverts to {:replace, fn}, original_effect: nil (SPEC row 13 stash-from-non-none)" do
      replace_fn = fn _captures, seg -> seg.raw_text end

      t_armed = %T{
        id: :ao04,
        source: :line,
        pattern: ~r/^ao04$/,
        owner: self(),
        notify: self(),
        effect: :gag_once,
        original_effect: {:replace, replace_fn}
      }

      :ets.insert(:eclipse_triggers_server_line, {{self(), :ao04}, t_armed})

      seg = line_seg("ao04")
      out = TriggerDispatcher.process(seg, nil)

      assert Eclipse.Segment.gagged?(out)

      [{_, reverted}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :ao04})
      assert reverted.effect == {:replace, replace_fn}
      assert Map.get(reverted, :original_effect) == nil
    end

    test "{:replace_once, raising_closure} — Logger.warning fired, seg unchanged, ETS reverts" do
      bad_closure = fn _captures, _seg -> raise "intentional error" end

      t_armed = %T{
        id: :ao05,
        source: :line,
        pattern: ~r/^ao05$/,
        owner: self(),
        notify: nil,
        effect: {:replace_once, bad_closure},
        original_effect: :none
      }

      :ets.insert(:eclipse_triggers_server_line, {{self(), :ao05}, t_armed})

      seg = line_seg("ao05")

      log =
        capture_log(fn ->
          out = TriggerDispatcher.process(seg, nil)
          assert out == seg
        end)

      assert log =~ "replace"

      [{_, reverted}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :ao05})
      assert reverted.effect == :none
    end

    test "{:replace_once, non_binary_closure} — Logger.warning fired, seg unchanged, ETS reverts" do
      non_binary_closure = fn _captures, _seg -> :not_a_string end

      t_armed = %T{
        id: :ao06,
        source: :line,
        pattern: ~r/^ao06$/,
        owner: self(),
        notify: nil,
        effect: {:replace_once, non_binary_closure},
        original_effect: :none
      }

      :ets.insert(:eclipse_triggers_server_line, {{self(), :ao06}, t_armed})

      seg = line_seg("ao06")

      log =
        capture_log(fn ->
          out = TriggerDispatcher.process(seg, nil)
          assert out == seg
        end)

      assert log =~ "replace"

      [{_, reverted}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :ao06})
      assert reverted.effect == :none
    end

    test "second matching segment AFTER revert sees reverted effect (single-segment-window invariant — Req 7)" do
      t_armed = %T{
        id: :ao07,
        source: :line,
        pattern: ~r/^ao07$/,
        owner: self(),
        notify: self(),
        effect: :gag_once,
        original_effect: :none
      }

      :ets.insert(:eclipse_triggers_server_line, {{self(), :ao07}, t_armed})

      seg = line_seg("ao07")

      # First pass: one-shot fires, gag applied
      out1 = TriggerDispatcher.process(seg, nil)
      assert Eclipse.Segment.gagged?(out1)

      # Second pass: reverted to :none, segment passes through unchanged
      out2 = TriggerDispatcher.process(seg, nil)
      refute Eclipse.Segment.gagged?(out2)
      assert out2 == seg
    end
  end

  describe "Phase 6.2 — dispatcher GenServer messages: :set_enabled, :set_enabled_all, :arm_one_shot (Reqs 3, 4, 8, 9)" do
    test "{:set_enabled, id, owner, false} returns :ok and ETS row is flipped (D-05)" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :se01,
          source: :line,
          pattern: ~r/^se01$/,
          owner: self()
        })

      assert :ok = GenServer.call(TriggerDispatcher, {:set_enabled, :se01, self(), false})
      [{_, row}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :se01})
      assert Map.get(row, :enabled) == false
    end

    test "{:set_enabled, id, owner, true} on different-owner row returns {:error, :not_found} (cross-owner key miss)" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :se02,
          source: :line,
          pattern: ~r/^se02$/,
          owner: self()
        })

      wrong_owner = spawn(fn -> receive do: (:die -> :ok) end)

      assert {:error, :not_found} =
               GenServer.call(TriggerDispatcher, {:set_enabled, :se02, wrong_owner, false})

      Process.exit(wrong_owner, :kill)
    end

    test "{:set_enabled, id, owner, _} on chain-marker row (length-N) flips chain-marker enabled (D-06 both shapes)" do
      {:ok, _} =
        Eclipse.Triggers.register_chain(%Eclipse.Chain{
          id: :se03,
          owner: self(),
          direction: :server,
          steps: [
            %{source: :line, pattern: ~r/^se03a$/, modifiers: %{}},
            %{source: :line, pattern: ~r/^se03b$/, modifiers: %{}}
          ],
          step_count: 2,
          effect: :none,
          reset_on_prompt: false,
          handler_fn: :on_se03
        })

      assert :ok = GenServer.call(TriggerDispatcher, {:set_enabled, :se03, self(), false})
      [{_, marker}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :se03})
      assert Map.get(marker, :enabled) == false
    end

    test "{:set_enabled} ALSO flips matching skeleton row in :eclipse_chain_skeletons (Pitfall 6 drift defense)" do
      {:ok, _} =
        Eclipse.Triggers.register_chain(%Eclipse.Chain{
          id: :se04,
          owner: self(),
          direction: :server,
          steps: [
            %{source: :line, pattern: ~r/^se04a$/, modifiers: %{}},
            %{source: :line, pattern: ~r/^se04b$/, modifiers: %{}}
          ],
          step_count: 2,
          effect: :none,
          reset_on_prompt: false,
          handler_fn: :on_se04
        })

      assert :ok = GenServer.call(TriggerDispatcher, {:set_enabled, :se04, self(), false})
      [{_, skeleton}] = :ets.lookup(:eclipse_chain_skeletons, {self(), :se04})
      assert Map.get(skeleton, :enabled, :not_present) == false
    end

    test "{:set_enabled_all, owner, false} rewrites all owner rows across buckets; idempotent (D-17 + Pitfall 7)" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :sea01,
          source: :line,
          pattern: ~r/^sea01$/,
          owner: self()
        })

      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :sea02,
          source: :prompt,
          pattern: ~r/^sea02$/,
          owner: self()
        })

      assert :ok = GenServer.call(TriggerDispatcher, {:set_enabled_all, self(), false})
      [{_, r1}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :sea01})
      [{_, r2}] = :ets.lookup(:eclipse_triggers_server_prompt, {self(), :sea02})
      assert Map.get(r1, :enabled) == false
      assert Map.get(r2, :enabled) == false

      # Idempotent second call
      assert :ok = GenServer.call(TriggerDispatcher, {:set_enabled_all, self(), false})
    end

    test "{:arm_one_shot, id, owner, :gag_once} on Trigger with effect: :none → row updated (D-05 arming)" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :aos01,
          source: :line,
          pattern: ~r/^aos01$/,
          owner: self()
        })

      assert :ok = GenServer.call(TriggerDispatcher, {:arm_one_shot, :aos01, self(), :gag_once})
      [{_, row}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :aos01})
      assert row.effect == :gag_once
      assert row.original_effect == :none
    end

    test "{:arm_one_shot} repeated before match — last kind wins; original_effect preserved from FIRST arm (Req 8 last-call-wins)" do
      replace_fn = fn _captures, seg -> seg.raw_text end

      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :aos02,
          source: :line,
          pattern: ~r/^aos02$/,
          owner: self(),
          effect: {:replace, replace_fn}
        })

      # First arm: :gag_once — original_effect stashed as {:replace, fn}
      assert :ok = GenServer.call(TriggerDispatcher, {:arm_one_shot, :aos02, self(), :gag_once})
      [{_, row1}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :aos02})
      assert row1.original_effect == {:replace, replace_fn}

      # Second arm: replace_once — kind changes, original_effect stays as {:replace, fn}
      assert :ok =
               GenServer.call(
                 TriggerDispatcher,
                 {:arm_one_shot, :aos02, self(), {:replace_once, "X"}}
               )

      [{_, row2}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :aos02})
      assert row2.effect == {:replace_once, "X"}
      assert row2.original_effect == {:replace, replace_fn}
    end

    test "{:arm_one_shot} on :conditional trigger returns {:error, :incompatible_with_conditional}; row unchanged (Req 9 + Pitfall 5)" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :aos03,
          source: :line,
          pattern: ~r/^aos03$/,
          owner: self(),
          effect: :conditional,
          notify: self()
        })

      assert {:error, :incompatible_with_conditional} =
               GenServer.call(TriggerDispatcher, {:arm_one_shot, :aos03, self(), :gag_once})

      [{_, row}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :aos03})
      assert row.effect == :conditional
      assert Map.get(row, :original_effect) == nil
    end

    test "{:arm_one_shot} when row is missing returns {:error, :not_found}" do
      assert {:error, :not_found} =
               GenServer.call(
                 TriggerDispatcher,
                 {:arm_one_shot, :nonexistent_arm, self(), :gag_once}
               )
    end

    test "D-08 orthogonality — :set_enabled false does NOT consume pending one-shot; re-enable + match consumes it" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :aos04,
          source: :line,
          pattern: ~r/^aos04$/,
          owner: self(),
          notify: self()
        })

      # Arm one-shot
      assert :ok = GenServer.call(TriggerDispatcher, {:arm_one_shot, :aos04, self(), :gag_once})

      # Disable — one-shot token must survive
      assert :ok = GenServer.call(TriggerDispatcher, {:set_enabled, :aos04, self(), false})
      [{_, row}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :aos04})
      assert row.effect == :gag_once
      assert row.original_effect == :none

      # Re-enable — token still present
      assert :ok = GenServer.call(TriggerDispatcher, {:set_enabled, :aos04, self(), true})

      # Matching segment consumes the one-shot
      seg = line_seg("aos04")
      out = TriggerDispatcher.process(seg, nil)
      assert Eclipse.Segment.gagged?(out)

      # After match: row reverted
      [{_, reverted}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :aos04})
      assert reverted.effect == :none
      assert Map.get(reverted, :original_effect) == nil
    end

    # Phase 6.2 D-15 + D-18 — chain-marker arming tests
    # These tests write chain-marker maps directly to a bucket via :ets.insert/2
    # (bypassing register_chain/1) to isolate the :arm_one_shot handler behavior.

    test ":arm_one_shot on length-1 chain-marker with effect: :none → :ok; marker has effect: :gag_once, original_effect: :none (D-15 + D-18)" do
      owner = self()

      marker = %{
        __chain__: true,
        chain_id: :cm_arm01,
        step_count: 1,
        owner: owner,
        direction: :server,
        source: :line,
        pattern: ~r/^cm_arm01$/,
        effect: :none,
        enabled: true,
        original_effect: nil,
        notify: owner
      }

      :ets.insert(:eclipse_triggers_server_line, {{owner, :cm_arm01}, marker})

      assert :ok = GenServer.call(TriggerDispatcher, {:arm_one_shot, :cm_arm01, owner, :gag_once})

      [{_, updated}] = :ets.lookup(:eclipse_triggers_server_line, {owner, :cm_arm01})
      assert Map.get(updated, :effect) == :gag_once
      assert Map.get(updated, :original_effect) == :none

      # D-18: skeleton NOT touched (no skeleton was registered, confirming no
      # side-effect write to :eclipse_chain_skeletons)
      assert :ets.lookup(:eclipse_chain_skeletons, {owner, :cm_arm01}) == []
    end

    test ":arm_one_shot on length-1 marker with replace effect → {:replace_once, X}; original preserved (D-15 + D-18)" do
      owner = self()
      replace_fn = fn _captures, seg -> seg.raw_text end

      marker = %{
        __chain__: true,
        chain_id: :cm_arm02,
        step_count: 1,
        owner: owner,
        direction: :server,
        source: :line,
        pattern: ~r/^cm_arm02$/,
        effect: {:replace, replace_fn},
        enabled: true,
        original_effect: nil,
        notify: owner
      }

      :ets.insert(:eclipse_triggers_server_line, {{owner, :cm_arm02}, marker})

      assert :ok =
               GenServer.call(
                 TriggerDispatcher,
                 {:arm_one_shot, :cm_arm02, owner, {:replace_once, "X"}}
               )

      [{_, updated}] = :ets.lookup(:eclipse_triggers_server_line, {owner, :cm_arm02})
      assert Map.get(updated, :effect) == {:replace_once, "X"}
      assert Map.get(updated, :original_effect) == {:replace, replace_fn}
    end

    test ":arm_one_shot on length-N chain-marker (step_count: 2) → {:error, :requires_length_1}; ETS unchanged (Req 11)" do
      owner = self()

      marker = %{
        __chain__: true,
        chain_id: :cm_arm03,
        step_count: 2,
        owner: owner,
        direction: :server,
        source: :line,
        pattern: ~r/^cm_arm03$/,
        effect: :none,
        enabled: true,
        original_effect: nil,
        notify: owner
      }

      :ets.insert(:eclipse_triggers_server_line, {{owner, :cm_arm03}, marker})

      assert {:error, :requires_length_1} =
               GenServer.call(TriggerDispatcher, {:arm_one_shot, :cm_arm03, owner, :gag_once})

      # ETS row must be unchanged
      [{_, still}] = :ets.lookup(:eclipse_triggers_server_line, {owner, :cm_arm03})
      assert Map.get(still, :effect) == :none
      assert Map.get(still, :original_effect) == nil
    end

    test ":arm_one_shot on chain-marker with effect: :conditional → {:error, :incompatible_with_conditional}; ETS unchanged (Req 9 parallel guard)" do
      owner = self()

      marker = %{
        __chain__: true,
        chain_id: :cm_arm04,
        step_count: 1,
        owner: owner,
        direction: :server,
        source: :line,
        pattern: ~r/^cm_arm04$/,
        effect: :conditional,
        enabled: true,
        original_effect: nil,
        notify: owner
      }

      :ets.insert(:eclipse_triggers_server_line, {{owner, :cm_arm04}, marker})

      assert {:error, :incompatible_with_conditional} =
               GenServer.call(TriggerDispatcher, {:arm_one_shot, :cm_arm04, owner, :gag_once})

      # ETS row must be unchanged
      [{_, still}] = :ets.lookup(:eclipse_triggers_server_line, {owner, :cm_arm04})
      assert Map.get(still, :effect) == :conditional
      assert Map.get(still, :original_effect) == nil
    end

    test ":arm_one_shot on length-1 chain-marker — chain skeleton NOT touched (D-18 runtime stash on marker only)" do
      owner = self()

      # Register a real chain so a skeleton exists in :eclipse_chain_skeletons
      {:ok, _} =
        Eclipse.Triggers.register_chain(%Eclipse.Chain{
          id: :cm_arm05,
          owner: owner,
          direction: :server,
          steps: [%{source: :line, pattern: ~r/^cm_arm05$/, modifiers: %{}}],
          step_count: 1,
          effect: :none,
          reset_on_prompt: false,
          handler_fn: :on_cm_arm05
        })

      # Capture skeleton's original effect before arming
      [{_, skeleton_before}] = :ets.lookup(:eclipse_chain_skeletons, {owner, :cm_arm05})
      assert Map.get(skeleton_before, :effect) == :none

      assert :ok = GenServer.call(TriggerDispatcher, {:arm_one_shot, :cm_arm05, owner, :gag_once})

      # Skeleton must NOT have changed (D-18 — runtime stash lives on marker only)
      [{_, skeleton_after}] = :ets.lookup(:eclipse_chain_skeletons, {owner, :cm_arm05})
      assert Map.get(skeleton_after, :effect) == :none
      assert Map.get(skeleton_after, :original_effect, :not_present) == :not_present

      # Bucket-walk marker SHOULD have been updated
      [{_, marker}] = :ets.lookup(:eclipse_triggers_server_line, {owner, :cm_arm05})
      assert Map.get(marker, :effect) == :gag_once
      assert Map.get(marker, :original_effect) == :none
    end
  end
end
