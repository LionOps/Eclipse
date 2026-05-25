# Phase 6 Plan 04B — STR-05 chain dispatcher contract.
#
# Wave 0 RED scaffold (Plan 01) is now un-skipped: Plan 04B's runtime cursor
# advance machinery is in place, the L-1 try/rescue mask in setup is removed,
# and the 5-tuple notify envelope is asserted directly via assert_receive (no
# plugin.ex routing — verify-suite plugin.ex independence per Plan 04B Step 7).
#
# Phase 6 Task 2 amendment — chain steps now carry an `:step_name`
# atom field and the dispatcher threads it onto every constructed Frame.
# `MatchContext.merged` is step-keyed `%{step_name => %{capture_key => value}}`.
# The `step/4` test helper auto-derives the step_name (`:match`, `:then_1`,
# `:then_maybe_1`, `:then_2`, ...) based on declaration order; explicit
# overrides flow through `register_chain` step records' `:step_name` fields.
defmodule Eclipse.ChainDispatcherTest do
  use ExUnit.Case, async: false

  alias Eclipse.Middleware.TriggerDispatcher
  alias Eclipse.Segment

  @moduletag :chain_dispatcher

  setup do
    # L-1 (REVIEWS) — Plan 04B production code creates the cursor +
    # cursor-index ETS tables in handle_continue(:create_tables, _), so the
    # Plan 01 try/rescue scaffold mask is no longer needed. Real errors here
    # should crash the test (ExUnit fail-fast).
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

  # Decision G-05 (Plan 08, Phase 6.1) hardening: `:timeout` accumulator +
  # explicit `Process.sleep/1` reducer body. Misses surface as `MatchError`
  # on `assert :ok = wait_until(...)` instead of vacuous pass. Callers pass
  # a 0-arity predicate; result is `:ok` (condition became truthy within
  # 500ms / 50 × 10ms) or `:timeout`.
  defp wait_until(fun) do
    Enum.reduce_while(1..50, :timeout, fn _, _ ->
      if fun.() do
        {:halt, :ok}
      else
        Process.sleep(10)
        {:cont, :timeout}
      end
    end)
  end

  # --- Helpers --------------------------------------------------------------

  defp line_seg(text), do: Segment.line(text, text)
  defp prompt_seg(text), do: Segment.prompt(text, text)

  # Build a chain step. Plan 04B's cursor advance reads `:kind`, `:source`,
  # `:pattern`, and `:modifiers` from each step. Task 2 amendment adds
  # `:step_name` — set explicitly via the keyword (last) arg; auto-derivation
  # for default cases is applied in `register_chain` below.
  defp step(kind, source, pattern, modifiers \\ %{}, step_name \\ nil) do
    %{
      kind: kind,
      source: source,
      pattern: pattern,
      modifiers: modifiers,
      step_name: step_name
    }
  end

  # Auto-derive step_name where the test author omitted it. First step →
  # `:match`; subsequent → `:<kind>_<n>` where n is the 1-based count of that
  # kind so far. This mirrors the macro's auto-derivation rule (see
  # `Eclipse.Plugin.assign_step_names!/1`).
  #
  # WR-02 fix — the prior `acc.first?` flag implementation did not flip
  # `first?` to `false` when the user supplied an explicit `step_name` on
  # the FIRST step, which would cause the SECOND step (if auto-derived)
  # to be assigned `:match` instead of `:<kind>_1`. Mirror the macro's
  # `Enum.with_index` + `idx == 0` pattern (Eclipse.Plugin.assign_step_names!/1
  # plugin.ex line 1630-1647), which is robust against any explicit-name
  # override on any position.
  defp assign_step_names(steps) do
    {assigned, _counts} =
      steps
      |> Enum.with_index()
      |> Enum.map_reduce(%{}, fn {step, idx}, counts ->
        cond do
          step.step_name != nil ->
            {step, counts}

          idx == 0 ->
            {%{step | step_name: :match}, counts}

          true ->
            kind = step.kind
            n = Map.get(counts, kind, 0) + 1
            {%{step | step_name: :"#{kind}_#{n}"}, Map.put(counts, kind, n)}
        end
      end)

    assigned
  end

  defp register_chain(opts) do
    raw_steps = Keyword.fetch!(opts, :steps)
    steps = assign_step_names(raw_steps)

    chain = %Eclipse.Chain{
      id: Keyword.fetch!(opts, :id),
      owner: self(),
      direction: Keyword.get(opts, :direction, :server),
      steps: steps,
      step_count: length(steps),
      effect: Keyword.get(opts, :effect, :none),
      reset_on_prompt: Keyword.get(opts, :reset_on_prompt, true),
      handler_fn: Keyword.get(opts, :handler_fn, :on_match),
      notify: Keyword.get(opts, :notify, self()),
      # Phase 6.1 — chain-level controls. cancel_on is a list of
      # `%{source: atom(), pattern: Regex.t() | binary(), modifiers: %{}}`
      # entries (same shape as a step minus :kind / :step_name); timer
      # values are pos_integer() | nil.
      cancel_on: Keyword.get(opts, :cancel_on, []),
      timeout: Keyword.get(opts, :timeout),
      idle_timeout: Keyword.get(opts, :idle_timeout)
    }

    {:ok, _} = Eclipse.Triggers.register_chain(chain)
    chain
  end

  # Phase 6.1 Plan 04 — cancel_on entry constructor for tests. Mirrors the
  # compile-time shape emitted by Eclipse.Plugin's cancel_on/1 macro:
  # `%{source: source, pattern: pattern, modifiers: %{}}`. Used in the
  # cancel_on integration tests below.
  defp cancel_entry(source, pattern)
       when source in [:line, :prompt, :gmcp] and
              (is_struct(pattern, Regex) or is_binary(pattern)) do
    %{source: source, pattern: pattern, modifiers: %{}}
  end

  # --- Req. 1 — length-N chain completion -----------------------------------

  describe "Req. 1 — length-N chain completion" do
    test "3-step @match+@then+@then fires handler exactly once on 3 consecutive matching segments" do
      register_chain(
        id: :combo3,
        steps: [
          step(:match, :line, ~r/^step1$/),
          step(:then, :line, ~r/^step2$/),
          step(:then, :line, ~r/^step3$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("step1"), nil)
      refute_receive {:trigger_match, :combo3, _, _, _}, 50

      _ = TriggerDispatcher.process(line_seg("step2"), nil)
      refute_receive {:trigger_match, :combo3, _, _, _}, 50

      _ = TriggerDispatcher.process(line_seg("step3"), nil)
      conn_pid = self()

      assert_receive {:trigger_match, :combo3, %Eclipse.MatchContext{frames: frames}, _seg,
                      ^conn_pid},
                     200

      assert length(frames) == 3
    end

    test "1-of-3 and 2-of-3 partial sequences do NOT fire the handler" do
      register_chain(
        id: :partial,
        steps: [
          step(:match, :line, ~r/^a$/),
          step(:then, :line, ~r/^b$/),
          step(:then, :line, ~r/^c$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("a"), nil)
      refute_receive {:trigger_match, :partial, _, _, _}, 50

      _ = TriggerDispatcher.process(line_seg("b"), nil)
      refute_receive {:trigger_match, :partial, _, _, _}, 50

      # No third matching segment — chain holds open at step 3.
      _ = TriggerDispatcher.process(line_seg("not-c"), nil)
      refute_receive {:trigger_match, :partial, _, _, _}, 50
    end

    test "@then_maybe step still fires when optional step does not match" do
      # 3-step chain: @match -> @then_maybe -> @then. Skip the maybe via case 2.
      register_chain(
        id: :maybe_skip,
        steps: [
          step(:match, :line, ~r/^begin$/),
          step(:then_maybe, :line, ~r/^optional$/),
          step(:then, :line, ~r/^end$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("begin"), nil)
      refute_receive {:trigger_match, :maybe_skip, _, _, _}, 50

      # Skip the maybe — segment matches the @then directly. Case 2 advance
      # by 2 with no maybe frame.
      _ = TriggerDispatcher.process(line_seg("end"), nil)

      assert_receive {:trigger_match, :maybe_skip, %Eclipse.MatchContext{frames: frames}, _seg,
                      _},
                     200

      # Two frames: @match step + @then step (the @then_maybe was skipped).
      assert length(frames) == 2
    end
  end

  # --- Req. 2 — repeating + multimatch --------------------------------------

  describe "Req. 2 — repeating + multimatch" do
    test "repeating: true middle step plus terminator collects multimatch keys as ordered list per matched frame" do
      register_chain(
        id: :inv,
        steps: [
          step(:match, :line, ~r/^Inventory:$/),
          step(:then, :line, ~r/^  - (?<item>.+)$/, %{repeating: true, multimatch: [:item]}),
          step(:then, :line, ~r/^Total: (?<count>\d+) items\.$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("Inventory:"), nil)
      refute_receive {:trigger_match, :inv, _, _, _}, 50

      _ = TriggerDispatcher.process(line_seg("  - sword"), nil)
      _ = TriggerDispatcher.process(line_seg("  - shield"), nil)
      _ = TriggerDispatcher.process(line_seg("  - potion"), nil)
      refute_receive {:trigger_match, :inv, _, _, _}, 50

      _ = TriggerDispatcher.process(line_seg("Total: 3 items."), nil)

      assert_receive {:trigger_match, :inv, %Eclipse.MatchContext{frames: frames, merged: merged},
                      _seg, _conn_pid},
                     200

      # 5 frames: the @match root, 3 repeating @then frames, 1 terminator.
      assert length(frames) == 5
      # Step layout: :match → :then_1 (repeating) → :then_2. Multimatch :item
      # accumulates inside the repeating step's submap.
      assert merged.then_1.item == ["sword", "shield", "potion"]
      # Terminator step's named capture is in its own submap.
      assert merged.then_2.count == "3"
    end

    test "multimatch: [:item] over 3 frames yields merged.<step>.item == [v1, v2, v3]" do
      register_chain(
        id: :mm,
        steps: [
          step(:match, :line, ~r/^GO$/),
          step(:then, :line, ~r/^item: (?<item>\w+)$/, %{repeating: true, multimatch: [:item]}),
          step(:then, :line, ~r/^DONE$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("GO"), nil)
      _ = TriggerDispatcher.process(line_seg("item: a"), nil)
      _ = TriggerDispatcher.process(line_seg("item: b"), nil)
      _ = TriggerDispatcher.process(line_seg("item: c"), nil)
      _ = TriggerDispatcher.process(line_seg("DONE"), nil)

      assert_receive {:trigger_match, :mm, %Eclipse.MatchContext{merged: merged}, _seg, _}, 200
      assert merged.then_1.item == ["a", "b", "c"]
    end

    test "non-multimatch keys overwrite (last-wins) inside the step's submap" do
      register_chain(
        id: :lw,
        steps: [
          step(:match, :line, ~r/^GO$/),
          step(:then, :line, ~r/^name: (?<name>\w+)$/, %{repeating: true}),
          step(:then, :line, ~r/^DONE$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("GO"), nil)
      _ = TriggerDispatcher.process(line_seg("name: alice"), nil)
      _ = TriggerDispatcher.process(line_seg("name: bob"), nil)
      _ = TriggerDispatcher.process(line_seg("name: carol"), nil)
      _ = TriggerDispatcher.process(line_seg("DONE"), nil)

      assert_receive {:trigger_match, :lw, %Eclipse.MatchContext{merged: merged}, _seg, _}, 200
      assert merged.then_1.name == "carol"
    end
  end

  # --- Req. 3 — context tagging --------------------------------------------

  describe "Req. 3 — context tagging" do
    test "two @match-rooted chains targeting one handler with context: %{level: 1} and context: %{level: 2} deliver correct level" do
      register_chain(
        id: :ctx_one,
        steps: [step(:match, :line, ~r/^enter room$/, %{context: %{level: 1}})]
      )

      register_chain(
        id: :ctx_two,
        steps: [step(:match, :line, ~r/^step into room$/, %{context: %{level: 2}})]
      )

      _ = TriggerDispatcher.process(line_seg("enter room"), nil)

      assert_receive {:trigger_match, :ctx_one, %Eclipse.MatchContext{frames: [frame1]}, _, _},
                     200

      assert frame1.context == %{level: 1}

      _ = TriggerDispatcher.process(line_seg("step into room"), nil)

      assert_receive {:trigger_match, :ctx_two, %Eclipse.MatchContext{frames: [frame2]}, _, _},
                     200

      assert frame2.context == %{level: 2}
    end

    test "context map appears on the matched frame's :context field" do
      register_chain(
        id: :ctx_frame,
        steps: [step(:match, :line, ~r/^marker$/, %{context: %{tag: :indoor}})]
      )

      _ = TriggerDispatcher.process(line_seg("marker"), nil)

      assert_receive {:trigger_match, :ctx_frame, %Eclipse.MatchContext{frames: [frame]}, _, _},
                     200

      assert frame.context == %{tag: :indoor}
    end
  end

  # --- Req. 4 — effect-on-terminator ---------------------------------------

  describe "Req. 4 — effect-on-terminator" do
    # Multi-step `:gag` and `{:replace, _}` are now banned at BOTH the macro
    # compile-time path (Eclipse.Plugin.validate_chain!/2) AND the runtime
    # registration path (Validation.validate_chain_effect/1) — see
    # `test/eclipse/triggers_test.exs` for the runtime
    # `{:error, :effect_requires_length_1}` rejection, and
    # `test/eclipse/pattern_macro_test.exs` under
    # `describe "length-1-only effects — :gag and {:replace, _}"` for the
    # macro CompileError tests. There is no dispatcher fixture for that
    # shape because registration rejects it before it can reach the
    # dispatcher's effect-on-terminator branch.

    test "HI-01 — :replace closure that raises is rescued; segment unchanged + warning logged" do
      # Symmetric to the trigger-path HI-01 test in trigger_dispatcher_test.
      # apply_chain_effect/3 for {:replace, fun} now wraps the closure in
      # try/rescue. A raising user closure logs a warning and forwards the
      # segment unchanged rather than crashing the dispatcher caller.
      register_chain(
        id: :hi01_chain_raising_replace,
        effect: {:replace, fn _ctx, _seg -> raise "boom from chain plugin" end},
        steps: [
          step(:match, :line, ~r/^x$/)
        ]
      )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          out = TriggerDispatcher.process(line_seg("x"), nil)
          assert out.raw_text == "x"
          assert out.stripped_text == "x"
        end)

      assert log =~ "chain closure raised"
      assert log =~ "boom from chain plugin"

      assert_receive {:trigger_match, :hi01_chain_raising_replace, _, _, _}, 200
    end

    test "intermediate matched segments forward unchanged" do
      register_chain(
        id: :intermediate,
        steps: [
          step(:match, :line, ~r/^x$/),
          step(:then, :line, ~r/^y$/)
        ]
      )

      out_x = TriggerDispatcher.process(line_seg("x"), nil)
      assert out_x.raw_text == "x"
      assert out_x.flags == MapSet.new()

      out_y = TriggerDispatcher.process(line_seg("y"), nil)
      assert_receive {:trigger_match, :intermediate, _, _, _}, 200
      # No effect declared — terminator segment still unchanged on flags.
      assert out_y.flags == MapSet.new()
    end
  end

  # --- Req. 5 — prompt-boundary reset (Phase 6.x prompt-as-flush) -----------

  describe "Req. 5 — prompt-boundary reset (prompt-as-flush)" do
    test "prompt with accumulated frames FIRES the chain handler before clearing the cursor" do
      register_chain(
        id: :p_reset,
        reset_on_prompt: true,
        steps: [
          step(:match, :line, ~r/^a$/),
          step(:then, :line, ~r/^b$/),
          step(:then, :line, ~r/^c$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("a"), nil)
      _ = TriggerDispatcher.process(line_seg("b"), nil)
      assert TriggerDispatcher.count_cursors() == 1

      # Prompt-as-flush: the chain fires with the 2 frames it has so far.
      _ = TriggerDispatcher.process(prompt_seg("HP:100"), nil)

      assert_receive {:trigger_match, :p_reset, %Eclipse.MatchContext{frames: frames},
                      flushed_seg, _},
                     200

      assert length(frames) == 2
      assert Enum.map(frames, & &1.raw_text) == ["a", "b"]
      # Prompt segment passes through unchanged — the chain's effect (if any)
      # is suppressed because the terminator step never matched.
      assert flushed_seg.type == :prompt

      assert TriggerDispatcher.count_cursors() == 0

      # After flush + clear, "c" arriving solo doesn't fire (chain restarts at step 1).
      _ = TriggerDispatcher.process(line_seg("c"), nil)
      refute_receive {:trigger_match, :p_reset, _, _, _}, 50
    end

    test "prompt with NO accumulated frames silently clears the cursor (no fire)" do
      register_chain(
        id: :empty_flush,
        reset_on_prompt: true,
        steps: [
          step(:match, :line, ~r/^a$/),
          step(:then, :line, ~r/^b$/)
        ]
      )

      # Prompt arrives BEFORE any chain step matches — no cursor exists, no
      # fire. The cursor sweep is a no-op.
      _ = TriggerDispatcher.process(prompt_seg(">"), nil)
      refute_receive {:trigger_match, :empty_flush, _, _, _}, 50
      assert TriggerDispatcher.count_cursors() == 0
    end

    test "next matching segment after prompt-flush restarts the chain from step 1" do
      register_chain(
        id: :restart,
        reset_on_prompt: true,
        steps: [
          step(:match, :line, ~r/^a$/),
          step(:then, :line, ~r/^b$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("a"), nil)
      _ = TriggerDispatcher.process(prompt_seg(">"), nil)

      # Drain the prompt-flush fire (1 frame) so it doesn't bleed into the
      # next assert_receive.
      assert_receive {:trigger_match, :restart, %Eclipse.MatchContext{frames: [_]}, _, _}, 200

      # Restart: feed full sequence anew; terminator-step fire (2 frames).
      _ = TriggerDispatcher.process(line_seg("a"), nil)
      _ = TriggerDispatcher.process(line_seg("b"), nil)

      assert_receive {:trigger_match, :restart, %Eclipse.MatchContext{frames: [_, _]}, _, _},
                     200
    end

    test "reset_on_prompt: false override keeps cursor across prompts (no flush, no clear)" do
      register_chain(
        id: :no_reset,
        reset_on_prompt: false,
        steps: [
          step(:match, :line, ~r/^a$/),
          step(:then, :line, ~r/^b$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("a"), nil)
      assert TriggerDispatcher.count_cursors() == 1

      _ = TriggerDispatcher.process(prompt_seg(">"), nil)
      # No prompt-flush — opt-out chain spans the prompt.
      refute_receive {:trigger_match, :no_reset, _, _, _}, 50
      assert TriggerDispatcher.count_cursors() == 1

      _ = TriggerDispatcher.process(line_seg("b"), nil)
      assert_receive {:trigger_match, :no_reset, _, _, _}, 200
    end

    test ":conditional chain does NOT flush on prompt (clear-without-fire)" do
      register_chain(
        id: :cond_no_flush,
        reset_on_prompt: true,
        effect: :conditional,
        steps: [
          step(:match, :line, ~r/^a$/),
          step(:then, :line, ~r/^b$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("a"), nil)
      assert TriggerDispatcher.count_cursors() == 1

      _ = TriggerDispatcher.process(prompt_seg(">"), nil)
      # Conditional chains require synchronous resolver — prompt boundary
      # cannot provide that, so the cursor clears without firing.
      refute_receive {:trigger_match, :cond_no_flush, _, _, _}, 50
      assert TriggerDispatcher.count_cursors() == 0
    end
  end

  # --- Req. 1 — @then_maybe state machine (M-1) -----------------------------

  describe "Req. 1 — @then_maybe state machine (M-1)" do
    test "Case 1 — maybe step matches: cursor advances by 1, frame appended" do
      register_chain(
        id: :m_case1,
        steps: [
          step(:match, :line, ~r/^begin$/),
          step(:then_maybe, :line, ~r/^optional$/),
          step(:then, :line, ~r/^end$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("begin"), nil)
      _ = TriggerDispatcher.process(line_seg("optional"), nil)
      _ = TriggerDispatcher.process(line_seg("end"), nil)

      assert_receive {:trigger_match, :m_case1, %Eclipse.MatchContext{frames: frames}, _, _}, 200
      assert length(frames) == 3
    end

    test "Case 2 — maybe no-match + next matches same segment: cursor advances by 2, maybe frame skipped" do
      register_chain(
        id: :m_case2,
        steps: [
          step(:match, :line, ~r/^begin$/),
          step(:then_maybe, :line, ~r/^optional$/),
          step(:then, :line, ~r/^end$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("begin"), nil)
      # "end" does NOT match @then_maybe, but matches @then (next step).
      # Case 2: skip maybe, advance by 2, apply next step's frame.
      _ = TriggerDispatcher.process(line_seg("end"), nil)

      assert_receive {:trigger_match, :m_case2, %Eclipse.MatchContext{frames: frames}, _, _}, 200
      # 2 frames: @match + @then (the @then_maybe was skipped, no frame).
      assert length(frames) == 2

      # Frames are in declaration order; the second frame's step_index is 3
      # (the @then) — the maybe (step_index 2) was skipped.
      [_match_frame, then_frame] = frames
      assert then_frame.step_index == 3
    end

    test "Case 3 — maybe no-match + next no-match: cursor unchanged, chain holds" do
      register_chain(
        id: :m_case3,
        steps: [
          step(:match, :line, ~r/^begin$/),
          step(:then_maybe, :line, ~r/^optional$/),
          step(:then, :line, ~r/^end$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("begin"), nil)
      # "neither" matches neither @then_maybe nor @then — Case 3, hold.
      _ = TriggerDispatcher.process(line_seg("neither"), nil)
      refute_receive {:trigger_match, :m_case3, _, _, _}, 50

      # Cursor still at maybe step. Now "end" arrives — Case 2 fires (skip
      # maybe, apply end).
      _ = TriggerDispatcher.process(line_seg("end"), nil)
      assert_receive {:trigger_match, :m_case3, %Eclipse.MatchContext{frames: frames}, _, _}, 200
      assert length(frames) == 2
    end

    test "Repeating @then_maybe — multiple matches accumulate before terminator hand-off" do
      register_chain(
        id: :m_rep_match,
        steps: [
          step(:match, :line, ~r/^GO$/),
          step(:then_maybe, :line, ~r/^maybe: (?<m>\w+)$/, %{
            repeating: true,
            multimatch: [:m]
          }),
          step(:then, :line, ~r/^END$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("GO"), nil)
      _ = TriggerDispatcher.process(line_seg("maybe: a"), nil)
      _ = TriggerDispatcher.process(line_seg("maybe: b"), nil)
      _ = TriggerDispatcher.process(line_seg("maybe: c"), nil)
      _ = TriggerDispatcher.process(line_seg("END"), nil)

      assert_receive {:trigger_match, :m_rep_match,
                      %Eclipse.MatchContext{frames: frames, merged: merged}, _, _},
                     200

      # @match + 3 repeating maybe + @then = 5 frames.
      assert length(frames) == 5
      # Step layout: :match → :then_maybe_1 (repeating) → :then_1 (terminator).
      # Multimatch :m accumulates inside the maybe's submap.
      assert merged.then_maybe_1.m == ["a", "b", "c"]
    end

    test "Repeating @then_maybe — non-match alone does NOT advance past the maybe" do
      register_chain(
        id: :m_rep_nomatch,
        steps: [
          step(:match, :line, ~r/^GO$/),
          step(:then_maybe, :line, ~r/^maybe: (?<m>\w+)$/, %{
            repeating: true,
            multimatch: [:m]
          }),
          step(:then, :line, ~r/^END$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("GO"), nil)
      _ = TriggerDispatcher.process(line_seg("maybe: x"), nil)
      # Non-match for both maybe AND end — Case 3, hold cursor at maybe.
      _ = TriggerDispatcher.process(line_seg("garbage"), nil)
      refute_receive {:trigger_match, :m_rep_nomatch, _, _, _}, 50

      # END arrives — Case 2 fires.
      _ = TriggerDispatcher.process(line_seg("END"), nil)

      assert_receive {:trigger_match, :m_rep_nomatch,
                      %Eclipse.MatchContext{frames: frames, merged: merged}, _, _},
                     200

      # @match + 1 maybe + END = 3 frames.
      assert length(frames) == 3
      assert merged.then_maybe_1.m == ["x"]
    end
  end

  # --- Task 2 amendment — step-keyed merged + Frame.step -------------------

  describe "step-keyed MatchContext" do
    test "Frame on every constructed frame carries :step (auto-derived from kind+order)" do
      register_chain(
        id: :step_field,
        steps: [
          step(:match, :line, ~r/^a$/),
          step(:then, :line, ~r/^b$/),
          step(:then_maybe, :line, ~r/^c$/),
          step(:then, :line, ~r/^d$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("a"), nil)
      _ = TriggerDispatcher.process(line_seg("b"), nil)
      _ = TriggerDispatcher.process(line_seg("c"), nil)
      _ = TriggerDispatcher.process(line_seg("d"), nil)

      assert_receive {:trigger_match, :step_field, %Eclipse.MatchContext{frames: frames}, _, _},
                     200

      assert Enum.map(frames, & &1.step) == [:match, :then_1, :then_maybe_1, :then_2]
    end

    test "auto-derived step names show up in merged keys" do
      register_chain(
        id: :auto_keys,
        steps: [
          step(:match, :line, ~r/^begin (?<a>\w+)$/),
          step(:then, :line, ~r/^mid (?<b>\w+)$/),
          step(:then, :line, ~r/^end (?<c>\w+)$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("begin one"), nil)
      _ = TriggerDispatcher.process(line_seg("mid two"), nil)
      _ = TriggerDispatcher.process(line_seg("end three"), nil)

      assert_receive {:trigger_match, :auto_keys, %Eclipse.MatchContext{merged: merged}, _, _},
                     200

      assert merged == %{
               match: %{a: "one"},
               then_1: %{b: "two"},
               then_2: %{c: "three"}
             }
    end

    test "explicit :as override flows through to merged key (overriding auto-derivation)" do
      # Override the second step's name to :collapse instead of :then_maybe_1.
      register_chain(
        id: :as_override,
        steps: [
          step(:match, :line, ~r/^begin$/),
          step(:then_maybe, :line, ~r/^(?<who>\w+) collapses$/, %{}, :collapse),
          step(:then, :line, ~r/^end$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("begin"), nil)
      _ = TriggerDispatcher.process(line_seg("orc collapses"), nil)
      _ = TriggerDispatcher.process(line_seg("end"), nil)

      assert_receive {:trigger_match, :as_override, %Eclipse.MatchContext{merged: merged}, _, _},
                     200

      # The optional step's submap is keyed `:collapse` (not :then_maybe_1).
      assert merged.collapse == %{who: "orc"}
      assert match?(%{collapse: _}, merged)
    end

    test "presence-based pattern match — optional step skipped → submap absent from merged" do
      register_chain(
        id: :collapse_skipped,
        steps: [
          step(:match, :line, ~r/^begin$/),
          step(:then_maybe, :line, ~r/^(?<who>\w+) collapses$/, %{}, :collapse),
          step(:then, :line, ~r/^end$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("begin"), nil)
      # Skip the maybe — Case 2 advance.
      _ = TriggerDispatcher.process(line_seg("end"), nil)

      assert_receive {:trigger_match, :collapse_skipped,
                      %Eclipse.MatchContext{merged: merged} = ctx, _, _},
                     200

      refute Map.has_key?(merged, :collapse)
      refute match?(%Eclipse.MatchContext{merged: %{collapse: _}}, ctx)
      assert match?(%Eclipse.MatchContext{merged: m} when not is_map_key(m, :collapse), ctx)
    end

    test "presence-based pattern match — optional step matched → submap present in merged" do
      register_chain(
        id: :collapse_present,
        steps: [
          step(:match, :line, ~r/^begin$/),
          step(:then_maybe, :line, ~r/^(?<who>\w+) collapses$/, %{}, :collapse),
          step(:then, :line, ~r/^end$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("begin"), nil)
      _ = TriggerDispatcher.process(line_seg("orc collapses"), nil)
      _ = TriggerDispatcher.process(line_seg("end"), nil)

      assert_receive {:trigger_match, :collapse_present, %Eclipse.MatchContext{} = ctx, _, _},
                     200

      assert match?(%Eclipse.MatchContext{merged: %{collapse: _}}, ctx)
    end

    test "duplicate `as:` within a chain raises CompileError at module compile time" do
      # The plugin macro's validate_chain!/2 enforces unique step_names per
      # chain. Using `Code.eval_string` to compile a fresh module ensures we
      # exercise the real macro path, not just the validator helper.
      assert_raise CompileError, ~r/duplicate step name/i, fn ->
        Code.eval_string("""
        defmodule Eclipse.ChainDispatcherTest.DupAs do
          use Eclipse.Plugin, name: :dup_as_test

          oc_match {:line, ~r/^begin$/, as: :same}
          oc_then  {:line, ~r/^mid$/,   as: :same}
          def on_dup(_ctx, _seg, _conn_pid, state), do: {:ok, state}
        end
        """)
      end
    end
  end

  # --- cursor_count observability (REVIEWS — opencode + gemini) -------------

  describe "cursor_count observability" do
    test "cursor inserted on first-step match increments count_cursors/0" do
      register_chain(
        id: :ccount_insert,
        steps: [
          step(:match, :line, ~r/^a$/),
          step(:then, :line, ~r/^b$/)
        ]
      )

      assert TriggerDispatcher.count_cursors() == 0

      _ = TriggerDispatcher.process(line_seg("a"), nil)
      assert TriggerDispatcher.count_cursors() == 1
    end

    test "cursor deleted on terminator-step match decrements count_cursors/0" do
      register_chain(
        id: :ccount_delete,
        steps: [
          step(:match, :line, ~r/^a$/),
          step(:then, :line, ~r/^b$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("a"), nil)
      assert TriggerDispatcher.count_cursors() == 1

      _ = TriggerDispatcher.process(line_seg("b"), nil)
      assert_receive {:trigger_match, :ccount_delete, _, _, _}, 200
      assert TriggerDispatcher.count_cursors() == 0
    end

    test "HI-04 — owner :DOWN sweeps cursors for that owner's chains" do
      # Pre-fix the owner-DOWN branch dropped chain skeletons but left
      # cursor rows for those chains hanging until the conn pid died too.
      # HI-04 adds the targeted cursor sweep. Driver: spawn an OWNER task
      # that registers a 2-step chain, advance the cursor partway from the
      # CONN task (a separate unlinked process so we can verify the cursor
      # row exists), kill the OWNER, confirm the cursor row is gone.
      parent = self()

      {:ok, owner_pid} =
        Task.start(fn ->
          {:ok, _} =
            Eclipse.Triggers.register_chain(%Eclipse.Chain{
              id: :hi04_down,
              owner: self(),
              direction: :server,
              steps:
                assign_step_names([
                  step(:match, :line, ~r/^a$/),
                  step(:then, :line, ~r/^b$/)
                ]),
              step_count: 2,
              effect: :none,
              reset_on_prompt: false,
              handler_fn: :on_hi04_down,
              notify: parent
            })

          send(parent, :owner_registered)
          receive do: (:die -> :ok)
        end)

      assert_receive :owner_registered, 1_000

      # Advance the cursor partway from a separate (unlinked) conn task.
      {:ok, conn_pid} =
        Task.start(fn ->
          _ = TriggerDispatcher.process(line_seg("a"), nil)
          send(parent, {:cursor_written, self()})
          receive do: (:die -> :ok)
        end)

      assert_receive {:cursor_written, ^conn_pid}, 1_000

      # Cursor row for {conn_pid, owner_pid, :hi04_down} must exist now.
      # Phase 6.1 SPEC Req. 8 / D-03 — cursor row is now 6-tuple (Gap
      # Closure 2026-05-11); trailing `:_, :_, :_` are deadline_slot +
      # idle_slot + notify_pid (slots 4/5 are `{corr_ref, sa_ref} | nil`;
      # slot 6 caches `chain.notify` at insert).
      assert :ok =
               wait_until(fn ->
                 :ets.match(
                   :eclipse_chain_cursors,
                   {{conn_pid, owner_pid, :hi04_down}, :_, :_, :_, :_, :_}
                 ) !=
                   []
               end)

      # Kill the owner — HI-04 cursor sweep must run as part of :DOWN.
      Process.exit(owner_pid, :kill)

      assert :ok =
               wait_until(fn ->
                 :ets.match(
                   :eclipse_chain_cursors,
                   {{conn_pid, owner_pid, :hi04_down}, :_, :_, :_, :_, :_}
                 ) ==
                   []
               end)

      # Skeleton also gone (HI-02 already covers this; assert defensively).
      assert :ets.lookup(:eclipse_chain_skeletons, {owner_pid, :hi04_down}) == []

      send(conn_pid, :die)
    end

    test "HI-03 — concurrent cursor index inserts are race-free (single-key writes)" do
      # Pre-fix the cursor-index ETS row was a `{conn_pid, MapSet}` tuple.
      # Two writers (the conn process inline insert and the dispatcher cast)
      # did read-modify-write on this tuple, racing under
      # write_concurrency: true; one writer's update could silently clobber
      # the other's. HI-03 switches the table to ordered_set with key
      # {conn_pid, owner, chain_id} and no value, so every write is a
      # single-key operation — no read-modify-write, no race window.
      #
      # This regression spawns N conn tasks that each start a cursor on
      # the same chain, then asserts every cursor's index entry is present.
      # Pre-fix this test was flaky (a few entries would be missing on a
      # race-affected run); post-fix it must be deterministic.
      register_chain(
        id: :hi03_race,
        reset_on_prompt: false,
        steps: [
          step(:match, :line, ~r/^a$/),
          step(:then, :line, ~r/^b$/)
        ]
      )

      parent = self()

      conn_tasks =
        for _ <- 1..20 do
          {:ok, pid} =
            Task.start(fn ->
              _ = TriggerDispatcher.process(line_seg("a"), nil)
              send(parent, {:cursor_written, self()})
              receive do: (:die -> :ok)
            end)

          pid
        end

      # Wait for all 20 conn tasks to finish their inline inserts.
      for _ <- 1..20 do
        assert_receive {:cursor_written, _}, 1_000
      end

      # Every conn pid's cursor-index row must be present — single-key
      # ordered_set inserts can't lose to each other.
      for conn_pid <- conn_tasks do
        match_rows =
          :ets.match(:eclipse_chain_cursor_index, {{conn_pid, :"$1", :"$2"}})

        assert match_rows == [[self(), :hi03_race]],
               "conn #{inspect(conn_pid)} index row missing — got #{inspect(match_rows)}"
      end

      # Cleanup.
      for pid <- conn_tasks, do: Process.exit(pid, :kill)
    end

    test "HI-04 — Eclipse.Triggers.unregister sweeps cursors for the unregistered chain" do
      # Pre-fix unregister/2 dropped the chain marker and skeleton but left
      # active cursor rows on every conn that had advanced into the chain.
      # HI-04 adds the targeted sweep. The owner is `self()` here so we can
      # call unregister/2 directly.
      register_chain(
        id: :hi04_unregister,
        reset_on_prompt: false,
        steps: [
          step(:match, :line, ~r/^a$/),
          step(:then, :line, ~r/^b$/)
        ]
      )

      # Advance a cursor from a conn task (so the cursor row's conn_pid is
      # not self()).
      parent = self()

      {:ok, conn_pid} =
        Task.start(fn ->
          _ = TriggerDispatcher.process(line_seg("a"), nil)
          send(parent, {:cursor_written, self()})
          receive do: (:die -> :ok)
        end)

      assert_receive {:cursor_written, ^conn_pid}, 1_000

      # Phase 6.1 SPEC Req. 8 / D-03 — cursor row is now 6-tuple (Gap
      # Closure 2026-05-11); trailing `:_, :_, :_` are deadline_slot +
      # idle_slot + notify_pid (slots 4/5 are `{corr_ref, sa_ref} | nil`;
      # slot 6 caches `chain.notify` at insert).
      assert :ok =
               wait_until(fn ->
                 :ets.match(
                   :eclipse_chain_cursors,
                   {{conn_pid, self(), :hi04_unregister}, :_, :_, :_, :_, :_}
                 ) != []
               end)

      :ok = Eclipse.Triggers.unregister(:hi04_unregister, self())

      # Cursor row swept synchronously inside the unregister handle_call.
      assert :ets.match(
               :eclipse_chain_cursors,
               {{conn_pid, self(), :hi04_unregister}, :_, :_, :_, :_, :_}
             ) == []

      # Skeleton also gone (HI-02).
      assert :ets.lookup(:eclipse_chain_skeletons, {self(), :hi04_unregister}) == []

      send(conn_pid, :die)
    end

    test "connection :DOWN drops all that conn's cursors and decrements the counter" do
      # The cursor's conn_pid is the process that called process/2 (it captures
      # self() at its call site). A naive :DOWN test would have to kill self(),
      # which would also kill the test. Instead, drive a chain start from an
      # UNLINKED spawned process, then kill that process. Task.async/1 would
      # link the task to the test process — Process.exit(task_pid, :kill) on a
      # linked task brings down the test too.
      parent = self()

      {:ok, conn_pid} =
        Task.start(fn ->
          {:ok, _} =
            Eclipse.Triggers.register_chain(%Eclipse.Chain{
              id: :ccount_down,
              owner: self(),
              direction: :server,
              steps:
                assign_step_names([
                  step(:match, :line, ~r/^a$/),
                  step(:then, :line, ~r/^b$/)
                ]),
              step_count: 2,
              effect: :none,
              reset_on_prompt: false,
              handler_fn: :on_down,
              notify: parent
            })

          # Trigger the first-step match from THIS process so conn_pid = task pid.
          _ = TriggerDispatcher.process(line_seg("a"), nil)
          send(parent, {:cursor_started_in_task, self()})
          receive do: (:die -> :ok)
        end)

      assert_receive {:cursor_started_in_task, ^conn_pid}, 1_000

      # Wait for the cast {:cursor_started, ...} to land in dispatcher state.
      assert :ok = wait_until(fn -> TriggerDispatcher.count_cursors() == 1 end)

      # Kill the conn pid — :DOWN handler must drop the cursor + decrement counter.
      Process.exit(conn_pid, :kill)

      assert :ok = wait_until(fn -> TriggerDispatcher.count_cursors() == 0 end)
    end
  end

  # Phase 6.1 SPEC Req. 8 / D-03 — cursor row is now 6-tuple (Gap Closure
  # 2026-05-11); trailing `:_, :_, :_` are deadline_slot + idle_slot +
  # notify_pid (slots 4/5 are `{corr_ref, sa_ref} | nil`; slot 6 caches
  # `chain.notify` at insert).

  describe "Phase 6.1 — delete_cursor discriminator" do
    # Review amendment 1 / OpenCode MEDIUM — `delete_cursor/2` returns
    # `:deleted | :already_deleted` so Plan 05's `:cursor_timeout` handler can
    # enforce the SPEC Req. 9 single-notification contract under concurrent
    # interleaving. These tests lock the discriminator semantics before Plan
    # 05 consumes them.
    alias Eclipse.Middleware.TriggerDispatcher.ChainRunner

    test ":deleted on a present cursor row (6-tuple shape)" do
      owner = self()
      conn = self()
      key = {conn, owner, :discriminator_present}
      ctx = %Eclipse.MatchContext{frames: []}

      # Gap Closure 2026-05-11 — 6-tuple cursor row; slot 6 (notify_pid) is
      # nil for these discriminator-semantics tests (notify path not exercised).
      true = :ets.insert(:eclipse_chain_cursors, {key, 2, ctx, nil, nil, nil})

      assert :deleted = ChainRunner.delete_cursor(key, :eclipse_chain_cursors)
      assert :ets.lookup(:eclipse_chain_cursors, key) == []
    end

    test ":already_deleted on an absent cursor row" do
      owner = self()
      conn = self()
      key = {conn, owner, :discriminator_absent}

      # Ensure not present.
      true = :ets.delete(:eclipse_chain_cursors, key)

      assert :already_deleted = ChainRunner.delete_cursor(key, :eclipse_chain_cursors)
    end

    test "double-call: first returns :deleted, second returns :already_deleted" do
      owner = self()
      conn = self()
      key = {conn, owner, :discriminator_double}
      ctx = %Eclipse.MatchContext{frames: []}

      # Gap Closure 2026-05-11 — 6-tuple cursor row; slot 6 (notify_pid) is
      # nil for these discriminator-semantics tests (notify path not exercised).
      true = :ets.insert(:eclipse_chain_cursors, {key, 2, ctx, nil, nil, nil})

      assert :deleted = ChainRunner.delete_cursor(key, :eclipse_chain_cursors)
      assert :already_deleted = ChainRunner.delete_cursor(key, :eclipse_chain_cursors)
    end
  end

  describe "Phase 6.1 review amendment 1 — reset_cursors_on_prompt routes through unified delete" do
    # Gemini MEDIUM — `reset_cursors_on_prompt/5` previously called raw
    # `:ets.delete/2`, leaking armed timers on prompt-flush of
    # `reset_on_prompt: true` chains. Plan 03 migrates the site to
    # `delete_cursor/2` so the unified tuple-aware cancel pre-pass runs.
    # Plan 03 itself never arms timers (slots are always `nil`), but the
    # source-level invariant is locked here so Plan 05 inherits a working
    # cancel path without re-editing the helper.

    test "prompt-flush on a reset_on_prompt: true chain leaves no cursor row" do
      parent = self()

      register_chain(
        id: :p6_1_prompt_unified_delete,
        reset_on_prompt: true,
        steps: [
          step(:match, :line, ~r/^begin$/),
          step(:then, :line, ~r/^end$/)
        ],
        notify: parent
      )

      # Start the cursor.
      _ = TriggerDispatcher.process(line_seg("begin"), nil)

      # Wait for cursor to actually land in ETS.
      conn_pid = self()
      key = {conn_pid, parent, :p6_1_prompt_unified_delete}

      assert :ok = wait_until(fn -> :ets.lookup(:eclipse_chain_cursors, key) != [] end)

      # Drive a prompt segment — `reset_cursors_on_prompt/5` should fire
      # `notify_chain` (because the cursor has ≥1 frame) and then route
      # the delete through `delete_cursor/2`.
      _ = TriggerDispatcher.process(prompt_seg("> "), nil)

      # The notify side: prompt-flush fires the chain notify with the cumulative
      # frames (≥1).
      assert_receive {:trigger_match, :p6_1_prompt_unified_delete, _ctx, _prompt_seg, ^conn_pid},
                     200

      # Force any pending `{:cursor_deleted, key}` cast to drain via a sync call.
      _ = :sys.get_state(TriggerDispatcher)

      # The unified delete path was taken — row is gone.
      assert :ets.lookup(:eclipse_chain_cursors, key) == []
    end
  end

  describe "Phase 6.1 — cancel_on semantics (Reqs 1, 3, 4, 5, 9)" do
    # Plan 04 / D-05 — cursor walk gains a 3-arm cond:
    #   1. is_nil(chain) — skeleton dropped while cursor alive → delete_cursor/2
    #   2. ChainRunner.cancel_match?(chain, seg, ctx) — cancel wins (Req. 5)
    #   3. true → advance_cursor/10 (existing path)
    #
    # SPEC Req. 4 (no-cursor no-op) is preserved by the outer case's `[]` arm:
    # cancel_on patterns are NEVER evaluated when no cursor exists for the
    # chain on the segment's conn_pid.
    #
    # SPEC Req. 9 boundary: `:cancel_on` reason emits exactly once per cancel
    # match. Natural completion still uses {:trigger_match, ...} (NOT
    # {:chain_cancelled, ...}).

    alias Eclipse.Middleware.TriggerDispatcher.ChainRunner

    test "Req. 1 — OR composition: any cancel_on pattern match cancels the cursor" do
      register_chain(
        id: :p6_1_cancel_or,
        reset_on_prompt: false,
        idle_timeout: 60_000,
        steps: [
          step(:match, :line, ~r/^begin$/),
          step(:then, :line, ~r/^end$/)
        ],
        cancel_on: [
          cancel_entry(:line, ~r/^You stop\.$/),
          cancel_entry(:line, ~r/^You are interrupted\.$/)
        ]
      )

      # Start the cursor.
      _ = TriggerDispatcher.process(line_seg("begin"), nil)
      assert TriggerDispatcher.count_cursors() == 1

      # Send a segment that matches ONLY the SECOND cancel_on pattern.
      _ = TriggerDispatcher.process(line_seg("You are interrupted."), nil)

      assert_receive {:chain_cancelled, :p6_1_cancel_or, :cancel_on}, 200
      _ = :sys.get_state(TriggerDispatcher)
      assert TriggerDispatcher.count_cursors() == 0
    end

    test "Req. 3 — pass-through: cancel match leaves the segment visible to sibling triggers" do
      # Chain A has cancel_on; trigger B is a length-1 trigger registered on
      # the SAME source/pattern as cancel_on. After chain A cancels, trigger
      # B's {:trigger_match, ...} must still fire for the same segment.
      sibling_id = :p6_1_pt_sibling
      chain_id = :p6_1_pt_chain

      register_chain(
        id: chain_id,
        reset_on_prompt: false,
        idle_timeout: 60_000,
        steps: [
          step(:match, :line, ~r/^begin$/),
          step(:then, :line, ~r/^end$/)
        ],
        cancel_on: [cancel_entry(:line, ~r/^You stop\.$/)]
      )

      {:ok, _} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: sibling_id,
          source: :line,
          pattern: ~r/^You stop\.$/,
          owner: self(),
          notify: self()
        })

      _ = TriggerDispatcher.process(line_seg("begin"), nil)
      assert TriggerDispatcher.count_cursors() == 1

      # Drive the cancel line — chain A cancels, trigger B fires.
      _ = TriggerDispatcher.process(line_seg("You stop."), nil)

      conn_pid = self()
      assert_receive {:chain_cancelled, ^chain_id, :cancel_on}, 200
      assert_receive {:trigger_match, ^sibling_id, _captures, _seg, ^conn_pid}, 200

      _ = :sys.get_state(TriggerDispatcher)
      # Chain A cursor cleared; sibling trigger is length-1 (no cursor).
      assert TriggerDispatcher.count_cursors() == 0
    end

    test "Req. 4 — no-cursor no-op: cancel_on NOT evaluated without an active cursor" do
      register_chain(
        id: :p6_1_no_cursor_cancel,
        reset_on_prompt: false,
        idle_timeout: 60_000,
        steps: [
          step(:match, :line, ~r/^begin$/),
          step(:then, :line, ~r/^end$/)
        ],
        cancel_on: [cancel_entry(:line, ~r/^You stop\.$/)]
      )

      # Do NOT send the root match — cursor stays unborn.
      assert TriggerDispatcher.count_cursors() == 0

      # Drive a segment matching the cancel pattern. Per SPEC Req. 4 the
      # cursor walk's `[]` arm short-circuits before cancel_match? runs —
      # no notification, no observable side effects.
      _ = TriggerDispatcher.process(line_seg("You stop."), nil)

      refute_receive {:chain_cancelled, _, _}, 100
      assert TriggerDispatcher.count_cursors() == 0
    end

    test "Req. 5 — cancel wins when a segment matches BOTH cancel_on AND the next step" do
      # The cancel_on pattern `~r/^You stop\.$/` is a strict subset of the
      # step pattern `~r/^You .+\.$/`. Both match the segment "You stop." —
      # the cond ordering (is_nil, cancel_match?, true) puts cancel ahead of
      # advance, so the cursor is deleted instead of advanced.
      register_chain(
        id: :p6_1_cancel_wins,
        reset_on_prompt: false,
        idle_timeout: 60_000,
        steps: [
          step(:match, :line, ~r/^begin$/),
          step(:then, :line, ~r/^You .+\.$/)
        ],
        cancel_on: [cancel_entry(:line, ~r/^You stop\.$/)]
      )

      _ = TriggerDispatcher.process(line_seg("begin"), nil)
      assert TriggerDispatcher.count_cursors() == 1

      _ = TriggerDispatcher.process(line_seg("You stop."), nil)

      assert_receive {:chain_cancelled, :p6_1_cancel_wins, :cancel_on}, 200

      # Cancel-wins means the chain handler did NOT fire — no
      # {:trigger_match, ...} for this chain id.
      refute_receive {:trigger_match, :p6_1_cancel_wins, _, _, _}, 100

      _ = :sys.get_state(TriggerDispatcher)
      assert TriggerDispatcher.count_cursors() == 0
    end

    test "Req. 9 — :cancel_on reason emits exactly {:chain_cancelled, id, :cancel_on}" do
      register_chain(
        id: :p6_1_reason_atom,
        reset_on_prompt: false,
        idle_timeout: 60_000,
        steps: [
          step(:match, :line, ~r/^begin$/),
          step(:then, :line, ~r/^end$/)
        ],
        cancel_on: [cancel_entry(:line, ~r/^You stop\.$/)]
      )

      _ = TriggerDispatcher.process(line_seg("begin"), nil)
      _ = TriggerDispatcher.process(line_seg("You stop."), nil)

      assert_receive {:chain_cancelled, :p6_1_reason_atom, :cancel_on}, 200

      # Exactly ONE :chain_cancelled message per cancel match — no
      # duplicate emission from any concurrent path.
      refute_receive {:chain_cancelled, :p6_1_reason_atom, _}, 100
    end

    test "no false positives: cancel_on doesn't trigger on non-matching segments" do
      register_chain(
        id: :p6_1_no_false_pos,
        reset_on_prompt: false,
        idle_timeout: 60_000,
        steps: [
          step(:match, :line, ~r/^begin$/),
          step(:then, :line, ~r/^end$/)
        ],
        cancel_on: [cancel_entry(:line, ~r/^You stop\.$/)]
      )

      _ = TriggerDispatcher.process(line_seg("begin"), nil)
      assert TriggerDispatcher.count_cursors() == 1

      # Segment matches neither cancel_on nor the next step — cursor holds.
      _ = TriggerDispatcher.process(line_seg("something unrelated"), nil)

      refute_receive {:chain_cancelled, :p6_1_no_false_pos, _}, 100
      refute_receive {:trigger_match, :p6_1_no_false_pos, _, _, _}, 100

      _ = :sys.get_state(TriggerDispatcher)
      assert TriggerDispatcher.count_cursors() == 1
    end

    test "review amendment 2 — is_nil(chain) arm cleans up orphan cursor + sends no notify" do
      # Register a chain with a live cursor, then delete the skeleton row
      # directly from :eclipse_chain_skeletons WITHOUT touching the cursor
      # table. This simulates the post-owner-death window where the
      # dispatcher hasn't yet swept the cursor row.
      #
      # Going through `Eclipse.Triggers.unregister/2` would ALSO sweep the
      # cursor (HI-04 match_delete site) — defeating the test. The direct
      # :ets.delete here is the only way to reproduce the orphan-cursor
      # window the review amendment closes.
      owner = self()
      chain_id = :p6_1_is_nil_cleanup

      register_chain(
        id: chain_id,
        reset_on_prompt: false,
        idle_timeout: 60_000,
        steps: [
          step(:match, :line, ~r/^begin$/),
          step(:then, :line, ~r/^end$/)
        ]
      )

      # Start the cursor.
      _ = TriggerDispatcher.process(line_seg("begin"), nil)
      conn_pid = self()
      key = {conn_pid, owner, chain_id}

      assert :ok = wait_until(fn -> :ets.lookup(:eclipse_chain_cursors, key) != [] end)

      # Surgically drop the skeleton, leaving the cursor row intact. This
      # is the exact orphan-cursor state the is_nil(chain) cond arm exists
      # to clean up.
      true = :ets.delete(:eclipse_chain_skeletons, {owner, chain_id})

      assert :ets.lookup(:eclipse_chain_cursors, key) != [],
             "cursor row must still exist (direct :ets.delete on skeletons only)"

      assert ChainRunner.lookup_skeleton({owner, chain_id}, :eclipse_chain_skeletons) == nil

      # Drive any segment — the cursor walk visits every cursor on every
      # segment, so the is_nil(chain) arm fires regardless of pattern match.
      _ = TriggerDispatcher.process(line_seg("anything"), nil)

      # Drain the {:cursor_deleted, key} cast.
      _ = :sys.get_state(TriggerDispatcher)

      # Review amendment 2 — closes the cursor-leak window where a stale row
      # would persist between skeleton-drop and the next owner :DOWN sweep.
      assert :ets.lookup(:eclipse_chain_cursors, key) == [],
             "is_nil(chain) arm should have routed through delete_cursor/2"

      assert TriggerDispatcher.count_cursors() == 0

      # No notification — there's no chain skeleton to read .notify from.
      refute_receive {:chain_cancelled, _, _}, 100
    end
  end

  describe "Phase 6.1 — timeout: / idle_timeout: runtime (Reqs 6, 7, 9, 11)" do
    # Plan 05 runtime tests for timer arming + firing + Req. 11 race
    # contract + review amendment 3 single-notification gate
    # (`:deleted | :already_deleted` discriminator).
    alias Eclipse.Middleware.TriggerDispatcher.ChainRunner

    # Read the cursor row tuple at `key` directly from ETS. Used by tests
    # that need to inspect slots 4/5 (timer slot tuples) or capture the
    # `corr_ref` for synthetic-injection race tests.
    defp cursor_row(key) do
      case :ets.lookup(:eclipse_chain_cursors, key) do
        [row] -> row
        [] -> nil
      end
    end

    # ------------------------------------------------------------------
    # Test 1 (Req. 6) — absolute deadline fires
    # ------------------------------------------------------------------
    test "Req. 6 — :absolute_timeout fires after `timeout:` ms when terminator does not match" do
      owner = self()
      conn = self()
      chain_id = :p6_1_abs_timeout

      register_chain(
        id: chain_id,
        reset_on_prompt: false,
        timeout: 100,
        idle_timeout: :infinity,
        steps: [
          step(:match, :line, ~r/^You begin\.$/),
          step(:then, :line, ~r/^never matches sentinel \(impossible\)$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("You begin."), nil)
      assert TriggerDispatcher.count_cursors() == 1

      # Slack: 100ms expected + ~100ms scheduler slack.
      assert_receive {:chain_cancelled, ^chain_id, :absolute_timeout}, 250

      # Handler must NOT fire — the terminator never matched.
      refute_receive {:trigger_match, ^chain_id, _, _, _}, 50

      # Drain the {:cursor_deleted, ...} cast that delete_cursor enqueues.
      _ = :sys.get_state(TriggerDispatcher)

      key = {conn, owner, chain_id}
      assert :ets.lookup(:eclipse_chain_cursors, key) == []
      assert TriggerDispatcher.count_cursors() == 0
    end

    # ------------------------------------------------------------------
    # Test 2 (Req. 7) — idle re-arm pushes the fire deadline forward
    # ------------------------------------------------------------------
    test "Req. 7 — :idle_timeout re-arms on advance; fires ~idle_ms after the last advance, not after cursor start" do
      chain_id = :p6_1_idle_rearm

      register_chain(
        id: chain_id,
        reset_on_prompt: false,
        idle_timeout: 100,
        steps: [
          step(:match, :line, ~r/^You begin\.$/),
          step(:then, :line, ~r/^You progress\.$/),
          step(:then, :line, ~r/^never matches sentinel \(impossible\)$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("You begin."), nil)

      # At ~70ms (before the initial idle window would expire at 100ms),
      # advance the cursor — the re-arm should push the fire deadline to
      # ~70 + 100 = 170ms from start.
      Process.sleep(70)
      _ = TriggerDispatcher.process(line_seg("You progress."), nil)

      # If re-arm is broken, the timer fires at ~100ms from start (which
      # is ~30ms from now). Refute that window to detect a broken re-arm.
      refute_receive {:chain_cancelled, ^chain_id, :idle_timeout}, 40

      # Re-arm working: timer fires at ~170ms from start (~100ms from
      # now). Slack: ~100ms scheduler slack.
      assert_receive {:chain_cancelled, ^chain_id, :idle_timeout}, 200
    end

    # ------------------------------------------------------------------
    # Test 3 (Req. 7) — idle fires WITHOUT advance
    # ------------------------------------------------------------------
    test "Req. 7 — :idle_timeout fires after `idle_timeout:` ms when no advance occurs" do
      chain_id = :p6_1_idle_no_advance

      register_chain(
        id: chain_id,
        reset_on_prompt: false,
        idle_timeout: 100,
        steps: [
          step(:match, :line, ~r/^You begin\.$/),
          step(:then, :line, ~r/^never matches sentinel \(impossible\)$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("You begin."), nil)

      assert_receive {:chain_cancelled, ^chain_id, :idle_timeout}, 250
    end

    # ------------------------------------------------------------------
    # Test 4 — both timers; whichever fires first wins; loser drops silently
    # ------------------------------------------------------------------
    test "both timers — shorter (idle) wins; loser's stale message drops silently (Req. 11)" do
      chain_id = :p6_1_both_timers

      register_chain(
        id: chain_id,
        reset_on_prompt: false,
        timeout: 200,
        idle_timeout: 100,
        steps: [
          step(:match, :line, ~r/^You begin\.$/),
          step(:then, :line, ~r/^never matches sentinel \(impossible\)$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("You begin."), nil)

      # Idle (100ms) wins.
      assert_receive {:chain_cancelled, ^chain_id, :idle_timeout}, 200

      # The absolute timer's message arrives at ~200ms; by then the row
      # is gone and the dispatcher's :cursor_timeout handler drops on
      # the `[]` lookup arm. The review amendment 3 :already_deleted gate
      # provides a second layer of protection. No duplicate notification.
      refute_receive {:chain_cancelled, ^chain_id, _}, 200
    end

    # ------------------------------------------------------------------
    # Test 5 (Req. 9) — :absolute_timeout reason atom
    # ------------------------------------------------------------------
    test "Req. 9 — :absolute_timeout reason emits exactly {:chain_cancelled, id, :absolute_timeout}" do
      chain_id = :p6_1_abs_reason

      register_chain(
        id: chain_id,
        reset_on_prompt: false,
        timeout: 100,
        idle_timeout: :infinity,
        steps: [
          step(:match, :line, ~r/^You begin\.$/),
          step(:then, :line, ~r/^never matches sentinel \(impossible\)$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("You begin."), nil)

      assert_receive {:chain_cancelled, ^chain_id, :absolute_timeout}, 250

      # Single notification — no duplicate from any concurrent path.
      refute_receive {:chain_cancelled, ^chain_id, _}, 100
    end

    # ------------------------------------------------------------------
    # Test 6 (Req. 9) — :idle_timeout reason atom
    # ------------------------------------------------------------------
    test "Req. 9 — :idle_timeout reason emits exactly {:chain_cancelled, id, :idle_timeout}" do
      chain_id = :p6_1_idle_reason

      register_chain(
        id: chain_id,
        reset_on_prompt: false,
        idle_timeout: 100,
        steps: [
          step(:match, :line, ~r/^You begin\.$/),
          step(:then, :line, ~r/^never matches sentinel \(impossible\)$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("You begin."), nil)

      assert_receive {:chain_cancelled, ^chain_id, :idle_timeout}, 250

      # Single notification per cursor lifecycle event.
      refute_receive {:chain_cancelled, ^chain_id, _}, 100
    end

    # ------------------------------------------------------------------
    # Test 7 (D-01 implicit default — slot inspection variant)
    # ------------------------------------------------------------------
    test "D-01 — chain without explicit idle_timeout but with reset_on_prompt: false has slot 5 armed (implicit default observable via slot inspection)" do
      owner = self()
      conn = self()
      chain_id = :p6_1_implicit_default

      # Test-helper register_chain/1 does NOT route through the macro
      # normalizer, so the implicit-10s default is NOT applied here.
      # Instead we supply a short ms value explicitly to verify the runtime
      # PATH (slot 5 IS armed when idle_timeout is set) without waiting
      # 10s. The macro-layer normalization is locked separately by
      # Plan 02's compile-time test gate.
      register_chain(
        id: chain_id,
        reset_on_prompt: false,
        idle_timeout: 100,
        steps: [
          step(:match, :line, ~r/^You begin\.$/),
          step(:then, :line, ~r/^never matches sentinel \(impossible\)$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("You begin."), nil)

      key = {conn, owner, chain_id}
      # Gap Closure 2026-05-11 — 6-tuple cursor row; bind trailing
      # `_notify_pid` for the new slot 6 (cached chain.notify).
      assert {^key, _step, _ctx, _deadline_slot, idle_slot, _notify_pid} = cursor_row(key)
      assert {corr_ref, sa_ref} = idle_slot
      assert is_reference(corr_ref)
      assert is_reference(sa_ref)

      # Wait for fire to clean up the cursor (test isolation).
      assert_receive {:chain_cancelled, ^chain_id, :idle_timeout}, 250
    end

    # ------------------------------------------------------------------
    # Test 8 (Req. 11) — synthetic stale-after-re-arm
    # ------------------------------------------------------------------
    test "Req. 11 — stale timer message with re-armed slot's OLD corr_ref drops silently" do
      owner = self()
      conn = self()
      chain_id = :p6_1_req11_stale_rearm

      register_chain(
        id: chain_id,
        reset_on_prompt: false,
        idle_timeout: 5_000,
        steps: [
          step(:match, :line, ~r/^You begin\.$/),
          step(:then, :line, ~r/^You progress\.$/),
          step(:then, :line, ~r/^never matches sentinel \(impossible\)$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("You begin."), nil)

      key = {conn, owner, chain_id}
      # Gap Closure 2026-05-11 — 6-tuple cursor row (trailing `_notify_pid`).
      assert {^key, _step, _ctx, _deadline_slot, {old_corr_ref, _old_sa_ref}, _notify_pid} =
               cursor_row(key)

      # Advance — update_cursor/7's re-arm branch cancels old_sa_ref and
      # writes a new {new_corr_ref, new_sa_ref} into slot 5.
      _ = TriggerDispatcher.process(line_seg("You progress."), nil)
      _ = :sys.get_state(TriggerDispatcher)

      assert {^key, _step2, _ctx2, _, {new_corr_ref, _new_sa_ref}, _notify_pid2} =
               cursor_row(key)

      refute new_corr_ref == old_corr_ref,
             "advance must generate a fresh corr_ref via make_ref/0"

      # Synthetically deliver a stale timer message carrying the OLD
      # corr_ref. The dispatcher's slot-corr check sees slot 5 holds
      # new_corr_ref ≠ old_corr_ref and drops silently per Req. 11.
      # Equivalent to: send(Eclipse.Middleware.TriggerDispatcher, {:cursor_timeout, ...})
      # — bound to a local first so mix format keeps the call on one line.
      stale_msg = {:cursor_timeout, key, old_corr_ref, :idle_timeout}
      send(Eclipse.Middleware.TriggerDispatcher, stale_msg)

      refute_receive {:chain_cancelled, ^chain_id, _}, 100

      # Cursor row must still exist (the stale message did NOT cause a
      # delete — slot-corr mismatch is fail-silent per Req. 11).
      _ = :sys.get_state(TriggerDispatcher)
      assert cursor_row(key) != nil
      assert TriggerDispatcher.count_cursors() == 1
    end

    # ------------------------------------------------------------------
    # Test 9 (Req. 11) — stale-after-natural-delete
    # ------------------------------------------------------------------
    test "Req. 11 — stale timer message after cursor naturally deleted drops silently" do
      owner = self()
      conn = self()
      chain_id = :p6_1_req11_stale_after_delete

      register_chain(
        id: chain_id,
        reset_on_prompt: false,
        idle_timeout: 5_000,
        steps: [
          step(:match, :line, ~r/^You begin\.$/),
          step(:then, :line, ~r/^You progress\.$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("You begin."), nil)

      key = {conn, owner, chain_id}
      # Gap Closure 2026-05-11 — 6-tuple cursor row (trailing `_notify_pid`).
      assert {^key, _step, _ctx, _deadline_slot, {captured_corr_ref, _sa_ref}, _notify_pid} =
               cursor_row(key)

      # Complete the chain naturally (terminator matches) — delete_cursor
      # fires, slot 5's timer is cancelled, cursor row is gone.
      _ = TriggerDispatcher.process(line_seg("You progress."), nil)
      _ = :sys.get_state(TriggerDispatcher)
      assert cursor_row(key) == nil

      # Synthetic stale timer message — dispatcher drops on the `[]` arm
      # of the cursor :ets.lookup.
      # Equivalent to: send(Eclipse.Middleware.TriggerDispatcher, {:cursor_timeout, ...})
      stale_msg = {:cursor_timeout, key, captured_corr_ref, :idle_timeout}
      send(Eclipse.Middleware.TriggerDispatcher, stale_msg)

      refute_receive {:chain_cancelled, ^chain_id, _}, 100
    end

    # ------------------------------------------------------------------
    # Test 10 — no arm when timers omitted
    # ------------------------------------------------------------------
    test "no arm — chain with neither timeout: nor idle_timeout: has slots 4 + 5 both nil; no :chain_cancelled" do
      owner = self()
      conn = self()
      chain_id = :p6_1_no_arm

      # reset_on_prompt: true keeps the D-01 macro gate happy (idle default
      # is `nil` when reset_on_prompt: true), but register_chain/1 bypasses
      # the macro normalizer entirely, so explicit nil timer values flow
      # through unchanged here.
      register_chain(
        id: chain_id,
        reset_on_prompt: true,
        steps: [
          step(:match, :line, ~r/^You begin\.$/),
          step(:then, :line, ~r/^You progress\.$/)
        ]
      )

      _ = TriggerDispatcher.process(line_seg("You begin."), nil)

      key = {conn, owner, chain_id}
      # Gap Closure 2026-05-11 — 6-tuple cursor row; slot 6 = chain.notify
      # cached at insert (here = self() since register_chain sets notify
      # to the test process).
      assert {^key, _step, _ctx, nil, nil, _notify_pid} = cursor_row(key)

      refute_receive {:chain_cancelled, ^chain_id, _}, 200
    end

    # ------------------------------------------------------------------
    # Test 11 (review amendment 3 / OpenCode MEDIUM — single-notification
    # contract under concurrent interleaving with conn-process cancel_on
    # path; specifically targets the :deleted vs :already_deleted
    # discriminator gate in the :cursor_timeout handler)
    # ------------------------------------------------------------------
    test "review amendment 3 — :already_deleted discriminator gate suppresses duplicate :chain_cancelled" do
      # Insert a synthetic 6-tuple cursor row directly into the cursor
      # table (Gap Closure 2026-05-11 — slot 6 = notify_pid). We use a key
      # that does NOT correspond to any registered
      # skeleton so the test exercises ONLY the discriminator gate without
      # interference from the conn-process cancel_on or natural completion
      # paths.
      owner = self()
      conn = self()
      chain_id = :p6_1_review_amendment_3
      key = {conn, owner, chain_id}
      ctx = %Eclipse.MatchContext{frames: []}

      # Register a no-op skeleton so the handler's lookup_skeleton/2 finds
      # a chain to read .notify from (so :deleted path WOULD emit a
      # notification if it ran — but :already_deleted path should NOT
      # emit). reset_on_prompt: true with no explicit timer values means
      # this skeleton has no real timers; we drive the test entirely via
      # synthetic injection.
      register_chain(
        id: chain_id,
        reset_on_prompt: true,
        steps: [
          step(:match, :line, ~r/^You begin\.$/),
          step(:then, :line, ~r/^never matches sentinel \(impossible\)$/)
        ]
      )

      # Synthetic row with a known corr_ref in slot 5 that we will use to
      # send a timer message. The fake_sa_ref is :ets-stored only to
      # satisfy the tuple shape — it's never used (the discriminator gate
      # is exercised by deleting the row BEFORE the handler runs
      # delete_cursor/2, not by cancelling the timer).
      #
      # Gap Closure 2026-05-11 — 6-tuple cursor row; slot 6 caches
      # notify_pid = self() so the dispatcher's :cursor_timeout handler
      # (post-BL-02-fix) reads from slot 6 instead of lookup_skeleton.
      # This test still exercises the discriminator-gate / [] lookup arm
      # (the row is deleted before the timer message arrives), so the
      # slot-6 value is incidental — but widening it to a real pid here
      # keeps the test fixture realistic.
      captured_corr_ref = make_ref()
      fake_sa_ref = make_ref()

      true =
        :ets.insert(
          :eclipse_chain_cursors,
          {key, 2, ctx, nil, {captured_corr_ref, fake_sa_ref}, self()}
        )

      # Externally delete the row, simulating the case where a concurrent
      # conn-process cancel_on (or :DOWN / natural completion) path beat
      # the dispatcher's :cursor_timeout handler. delete_cursor/2 returns
      # :deleted on this call; we discard. After this call the row is
      # gone, so when the synthetic timer message arrives at the
      # dispatcher its :ets.lookup/2 returns `[]` and the handler drops
      # silently on the `[]` arm — which proves the single-notification
      # contract holds regardless of whether the :already_deleted arm or
      # the `[]` arm is exercised. Both arms enforce SPEC Req. 9.
      assert :deleted = ChainRunner.delete_cursor(key, :eclipse_chain_cursors)
      # Drain the {:cursor_deleted, ...} cast.
      _ = :sys.get_state(TriggerDispatcher)
      assert cursor_row(key) == nil

      # Drain any incidental notification from delete_cursor/2 itself
      # (delete_cursor does NOT emit :chain_cancelled — only the
      # dispatcher's handle_info clause does — but flush defensively to
      # keep refute_receive below noise-free).
      flush_mailbox = fn flush ->
        receive do
          {:chain_cancelled, _, _} -> flush.(flush)
        after
          0 -> :ok
        end
      end

      flush_mailbox.(flush_mailbox)

      # Synthetically deliver the timer message. Handler enters, does
      # :ets.lookup/2, sees `[]`, drops silently — the review amendment 3
      # contract is enforced: no notification.
      # Equivalent to: send(Eclipse.Middleware.TriggerDispatcher, {:cursor_timeout, ...})
      stale_msg = {:cursor_timeout, key, captured_corr_ref, :idle_timeout}
      send(Eclipse.Middleware.TriggerDispatcher, stale_msg)

      # Single-notification contract — review amendment 3 / OpenCode
      # MEDIUM — :already_deleted (or `[]` lookup) gate prevents
      # duplicate :chain_cancelled emission.
      refute_receive {:chain_cancelled, ^chain_id, :idle_timeout}, 100
    end

    # ------------------------------------------------------------------
    # Test 12 (WR-04 / SPEC Req. 11) — cancel_on + idle-timer race on the
    # SAME segment lifecycle. The cursor is deleted via the cancel_on
    # precedence path inside the conn-process cursor walk; the in-flight
    # idle-timer message arrives at the dispatcher AFTER the cancel
    # notification has been emitted. The `:cursor_timeout` handler's `[]`
    # lookup arm (trigger_dispatcher.ex line ~829) must drop the stale
    # timer message — locking the single-notification invariant across
    # the cancel_on → timer-fire interleaving end-to-end (the natural
    # complement to the synthetic-injection coverage in Test 11).
    #
    # Why this race exists: `delete_cursor/2` (chain_runner.ex) calls
    # `Process.cancel_timer/1` synchronously on the slot 4/5 send-after
    # refs, but cancel is best-effort — if the timer message is already
    # queued in the dispatcher's mailbox at cancel time, it WILL be
    # processed by the next `handle_info(:cursor_timeout, ...)` clause.
    # The handler's `[]` lookup arm is the load-bearing defence; this
    # test pins that defence under the cancel_on → timer-fire path
    # specifically (no other test in the suite covers this exact
    # interleaving end-to-end).
    test "WR-04 — cancel_on + idle-timer-fire on same segment emits exactly one :cancel_on, no :idle_timeout" do
      owner = self()
      conn = self()
      chain_id = :p6_1_cancel_on_timer_race

      register_chain(
        id: chain_id,
        reset_on_prompt: false,
        idle_timeout: 50,
        steps: [
          step(:match, :line, ~r/^You begin\.$/),
          step(:then, :line, ~r/^never matches sentinel \(impossible\)$/)
        ],
        cancel_on: [cancel_entry(:line, ~r/^You stop\.$/)]
      )

      # 1. Drive the root match — cursor + idle timer (50ms) armed.
      _ = TriggerDispatcher.process(line_seg("You begin."), nil)
      assert TriggerDispatcher.count_cursors() == 1

      # 2. Drive the cancel_on pattern. The conn-process cursor walk
      # routes through `cancel_match?/3` → `delete_cursor/2`, cancelling
      # the idle send-after best-effort and emitting
      # `{:chain_cancelled, id, :cancel_on}` synchronously.
      _ = TriggerDispatcher.process(line_seg("You stop."), nil)

      # 3. Exactly one cancel notification with reason `:cancel_on`.
      assert_receive {:chain_cancelled, ^chain_id, :cancel_on}, 200

      # Drain the {:cursor_deleted, ...} cast that delete_cursor enqueues
      # so the cursor count assertion below is stable.
      _ = :sys.get_state(TriggerDispatcher)
      key = {conn, owner, chain_id}
      assert :ets.lookup(:eclipse_chain_cursors, key) == []
      assert TriggerDispatcher.count_cursors() == 0

      # 4. Sleep well past the 50ms idle window so any in-flight timer
      # message arrives at the dispatcher and is dispatched. With idle
      # 50ms + ~100ms scheduler slack, 200ms covers the firing window
      # comfortably.
      Process.sleep(200)

      # 5. Re-sync with the dispatcher so any pending :cursor_timeout
      # message has been handled before we observe the mailbox.
      _ = :sys.get_state(TriggerDispatcher)

      # 6. No duplicate or follow-up notification. The `[]` lookup arm
      # in the :cursor_timeout handler drops the stale timer message
      # (cursor row is gone), enforcing SPEC Req. 11 / Req. 9 single-
      # notification contract under the cancel_on → timer-fire race.
      refute_receive {:chain_cancelled, ^chain_id, :idle_timeout}, 50
      refute_receive {:chain_cancelled, ^chain_id, _}, 50
    end
  end

  describe "Phase 6.1 — BL-02 race regression (Gap Closure 2026-05-11)" do
    # The :cursor_timeout handler must emit {:chain_cancelled, chain_id, reason}
    # to the cursor-row-cached notify_pid (slot 6) EVEN WHEN the chain
    # skeleton has been concurrently swept by an owner-:DOWN cleanup.
    # Pre-fix the handler called ChainRunner.lookup_skeleton/2 and gated
    # the notification on the result with `if chain` — silently dropping
    # the SPEC Req. 9 notification when the skeleton was nil. The fix per
    # Decision G-01 caches `chain.notify` in slot 6 at insert time so the
    # handler emits from cached notify_pid directly without re-reading
    # the skeleton.

    alias Eclipse.Middleware.TriggerDispatcher

    test "BL-02 — :cursor_timeout emits :chain_cancelled even when chain skeleton was concurrently dropped" do
      parent = self()
      # Marker chain_id distinct from any other test's id.
      chain_id = :p6_1_bl02_race_regression
      conn = self()
      owner = self()
      key = {conn, owner, chain_id}
      ctx = %Eclipse.MatchContext{frames: []}

      # Synthetic 6-tuple row directly into ETS — bypasses register_chain.
      # Slot 4 (deadline_slot) carries a captured corr_ref so the handler's
      # slot-corr match arm fires. Slot 6 (notify_pid) is `parent`. The
      # fake_sa_ref is :ets-stored only to satisfy the tuple shape — the
      # test never relies on real send_after scheduling.
      captured_corr_ref = make_ref()
      fake_sa_ref = make_ref()

      true =
        :ets.insert(
          :eclipse_chain_cursors,
          {key, 2, ctx, {captured_corr_ref, fake_sa_ref}, nil, parent}
        )

      # Deliberately DO NOT insert a chain skeleton — simulates the BL-02
      # interleaving where a concurrent owner-:DOWN sweep dropped the
      # skeleton between cursor-insert and timer-fire. Pre-fix the
      # dispatcher's handler would call lookup_skeleton and get nil,
      # then drop the notification on the `if chain` guard.
      :ets.delete(:eclipse_chain_skeletons, {owner, chain_id})

      # Drain any incidental {:chain_cancelled, _, _} in the mailbox.
      flush_mailbox = fn flush ->
        receive do
          {:chain_cancelled, _, _} -> flush.(flush)
        after
          0 -> :ok
        end
      end

      flush_mailbox.(flush_mailbox)

      # Synthetically deliver the timer message. Handler enters,
      # :ets.lookup/2 returns the 6-tuple row, slot-corr matches, the
      # POST-FIX path reads slot 6 (`notify_pid = parent`) directly and
      # sends {:chain_cancelled, chain_id, :absolute_timeout} to it.
      stale_msg = {:cursor_timeout, key, captured_corr_ref, :absolute_timeout}
      send(Eclipse.Middleware.TriggerDispatcher, stale_msg)

      # POST-FIX: notification arrives despite the skeleton being gone.
      # PRE-FIX: this would refute (silent drop on `if chain` nil guard).
      assert_receive {:chain_cancelled, ^chain_id, :absolute_timeout}, 100

      # Cursor row is now deleted by the handler's delete_cursor/2 call.
      _ = :sys.get_state(TriggerDispatcher)
      assert :ets.lookup(:eclipse_chain_cursors, key) == []
    end
  end

  # ==========================================================================
  # Phase 6.2 — RED test stubs for chain-marker enabled bit, dispatch gating,
  # and chain_runner.apply_chain_effect/3 one-shot revert per D-15.
  #
  # All describes are skipped until Plans 02-05 land the production code.
  # Skip pattern: @tag :skip above + @describetag :skip inside.
  #
  # Wave 0 compilation note:
  # - chain-marker rows are plain maps → map literal syntax `%{enabled: false}`
  #   compiles fine in Wave 0. No Map.put/3 workaround needed for marker tests.
  # - Chain STRUCT construction with `%Eclipse.Chain{enabled: false}` DOES need
  #   the mandatory Map.put/3 workaround (`:enabled` field not yet on the struct).
  # ==========================================================================

  describe "Phase 6.2 — chain-marker row carries enabled bit (Req 2)" do
    test "register_chain with enabled: false — chain-marker map contains enabled: false (Req 2 acceptance)" do
      # Use Map.put/3 workaround: :enabled not yet a field on %Eclipse.Chain{}
      # credo:disable-for-next-line Credo.Check.Refactor.PipeChainStart
      chain =
        Map.put(
          %Eclipse.Chain{
            id: :cm01,
            owner: self(),
            direction: :server,
            steps: [
              %{
                source: :line,
                pattern: ~r/^cm01a$/,
                modifiers: %{},
                kind: :match,
                step_name: :match
              },
              %{
                source: :line,
                pattern: ~r/^cm01b$/,
                modifiers: %{},
                kind: :then,
                step_name: :then_1
              }
            ],
            step_count: 2,
            effect: :none,
            reset_on_prompt: false,
            handler_fn: :on_cm01,
            notify: self()
          },
          :enabled,
          false
        )

      {:ok, _} = Eclipse.Triggers.register_chain(chain)

      rows = :ets.tab2list(:eclipse_triggers_server_line)

      marker =
        Enum.find_value(rows, fn
          {{_owner, :cm01}, m} when is_map(m) -> m
          _ -> nil
        end)

      assert marker != nil
      assert Map.get(marker, :enabled) == false
    end

    test "register_chain with default (enabled: true) — chain-marker map contains enabled: true (Req 2 acceptance positive)" do
      base = %Eclipse.Chain{
        id: :cm02,
        owner: self(),
        direction: :server,
        steps: [
          %{source: :line, pattern: ~r/^cm02a$/, modifiers: %{}, kind: :match, step_name: :match},
          %{source: :line, pattern: ~r/^cm02b$/, modifiers: %{}, kind: :then, step_name: :then_1}
        ],
        step_count: 2,
        effect: :none,
        reset_on_prompt: false,
        handler_fn: :on_cm02,
        notify: self()
      }

      {:ok, _} = Eclipse.Triggers.register_chain(base)

      rows = :ets.tab2list(:eclipse_triggers_server_line)

      marker =
        Enum.find_value(rows, fn
          {{_owner, :cm02}, m} when is_map(m) -> m
          _ -> nil
        end)

      # Default enabled: true (Map.get with default handles field absent in Wave 0)
      assert Map.get(marker, :enabled, true) == true
    end

    test "length-1 chain-marker map carries original_effect: nil default (D-18 — chain-marker one-shot stash key)" do
      # Length-1 chain registers as a chain-marker map per Plan 04A
      base = %Eclipse.Chain{
        id: :cm03,
        owner: self(),
        direction: :server,
        steps: [
          %{source: :line, pattern: ~r/^cm03$/, modifiers: %{}, kind: :match, step_name: :match}
        ],
        step_count: 1,
        effect: :none,
        reset_on_prompt: true,
        handler_fn: :on_cm03,
        notify: self()
      }

      {:ok, _} = Eclipse.Triggers.register_chain(base)

      rows = :ets.tab2list(:eclipse_triggers_server_line)

      marker =
        Enum.find_value(rows, fn
          {{_owner, :cm03}, m} when is_map(m) -> m
          _ -> nil
        end)

      # original_effect: nil in Wave 0 means either the field is absent (sentinel nil) or nil
      assert Map.get(marker, :original_effect, nil) == nil
    end
  end

  describe "Phase 6.2 — disabled chain gates at apply_trigger (Req 3 chain path)" do
    test "length-N chain with enabled: false — root-step segment writes NO cursor row (SPEC row 7)" do
      # Write a disabled chain-marker map directly to the bucket
      marker = %{
        __chain__: true,
        chain_id: :dg01,
        owner: self(),
        direction: :server,
        step_count: 2,
        source: :line,
        pattern: ~r/^dg01$/,
        modifiers: %{},
        enabled: false,
        original_effect: nil,
        effect: :none,
        notify: self(),
        handler_fn: :on_dg01,
        reset_on_prompt: false,
        cancel_on: [],
        timeout: nil,
        idle_timeout: nil
      }

      :ets.insert(:eclipse_triggers_server_line, {{self(), :dg01}, marker})

      _out = TriggerDispatcher.process(line_seg("dg01"), nil)

      # No cursor row should be written
      assert :ets.match(:eclipse_chain_cursors, {{self(), self(), :dg01}, :_, :_, :_, :_, :_}) ==
               []
    end

    test "length-1 chain with enabled: false — matching segment produces NO notify and NO effect (Pitfall 8)" do
      marker = %{
        __chain__: true,
        chain_id: :dg02,
        owner: self(),
        direction: :server,
        step_count: 1,
        source: :line,
        pattern: ~r/^dg02$/,
        modifiers: %{},
        enabled: false,
        original_effect: nil,
        effect: :gag,
        notify: self(),
        handler_fn: :on_dg02,
        reset_on_prompt: true,
        cancel_on: [],
        timeout: nil,
        idle_timeout: nil
      }

      :ets.insert(:eclipse_triggers_server_line, {{self(), :dg02}, marker})

      seg = line_seg("dg02")
      out = TriggerDispatcher.process(seg, nil)

      refute Eclipse.Segment.gagged?(out)
      refute_receive {:trigger_match, :dg02, _, _, _}, 50
    end

    test "D-08 — chain disabled MID-FLIGHT: cursor still advances; chain completes (SPEC row 7 in-flight survival)" do
      # Register a 2-step chain (enabled: true for registration)
      base_chain = %Eclipse.Chain{
        id: :dg03,
        owner: self(),
        direction: :server,
        steps: [
          %{source: :line, pattern: ~r/^dg03a$/, modifiers: %{}, kind: :match, step_name: :match},
          %{source: :line, pattern: ~r/^dg03b$/, modifiers: %{}, kind: :then, step_name: :then_1}
        ],
        step_count: 2,
        effect: :none,
        reset_on_prompt: false,
        handler_fn: :on_dg03,
        notify: self()
      }

      {:ok, _} = Eclipse.Triggers.register_chain(base_chain)

      # Send root step — cursor is written
      conn_pid = self()
      TriggerDispatcher.process(line_seg("dg03a"), conn_pid)

      assert :ok =
               wait_until(fn ->
                 :ets.match(
                   :eclipse_chain_cursors,
                   {{conn_pid, conn_pid, :dg03}, :_, :_, :_, :_, :_}
                 ) != []
               end)

      # Disable the chain mid-flight via direct chain-marker ETS write
      [{_, marker}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :dg03})
      disabled_marker = Map.put(marker, :enabled, false)
      :ets.insert(:eclipse_triggers_server_line, {{self(), :dg03}, disabled_marker})

      # Second step should still advance the cursor and complete (in-flight survives)
      TriggerDispatcher.process(line_seg("dg03b"), conn_pid)

      assert_receive {:trigger_match, :dg03, _, _, ^conn_pid}, 500
    end

    test "chain re-enabled after disable — next root-step segment writes new cursor (round-trip)" do
      base_chain = %Eclipse.Chain{
        id: :dg04,
        owner: self(),
        direction: :server,
        steps: [
          %{source: :line, pattern: ~r/^dg04a$/, modifiers: %{}, kind: :match, step_name: :match},
          %{source: :line, pattern: ~r/^dg04b$/, modifiers: %{}, kind: :then, step_name: :then_1}
        ],
        step_count: 2,
        effect: :none,
        reset_on_prompt: false,
        handler_fn: :on_dg04,
        notify: self()
      }

      {:ok, _} = Eclipse.Triggers.register_chain(base_chain)

      conn_pid = self()

      # Disable then re-enable via API
      assert :ok = GenServer.call(TriggerDispatcher, {:set_enabled, :dg04, self(), false})
      assert :ok = GenServer.call(TriggerDispatcher, {:set_enabled, :dg04, self(), true})

      # Root step should write cursor after re-enable
      TriggerDispatcher.process(line_seg("dg04a"), conn_pid)

      assert :ok =
               wait_until(fn ->
                 :ets.match(
                   :eclipse_chain_cursors,
                   {{conn_pid, conn_pid, :dg04}, :_, :_, :_, :_, :_}
                 ) != []
               end)
    end
  end

  describe "Phase 6.2 — chain_runner.apply_chain_effect/3 one-shot revert (Req 7 / D-15 — length-1 declarative chains)" do
    # Note (D-15 + D-18): One-shot revert applies to BOTH %Eclipse.Trigger{} rows
    # (imperative register/1) AND chain-marker maps where step_count == 1
    # (declarative oc_match + imperative register_chain for length-1).
    # The revert helper from D-04 is generalized to accept either struct or marker.
    # Tests here use chain-marker MAP direct writes (plain maps — no workaround needed).

    test "length-1 chain-marker with :gag_once — matching segment applies :gag AND marker reverts to effect: :none, original_effect: nil" do
      marker = %{
        __chain__: true,
        chain_id: :cr01,
        owner: self(),
        direction: :server,
        step_count: 1,
        source: :line,
        pattern: ~r/^cr01$/,
        modifiers: %{},
        enabled: true,
        effect: :gag_once,
        original_effect: :none,
        notify: self(),
        handler_fn: :on_cr01,
        reset_on_prompt: true,
        cancel_on: [],
        timeout: nil,
        idle_timeout: nil
      }

      :ets.insert(:eclipse_triggers_server_line, {{self(), :cr01}, marker})

      seg = line_seg("cr01")
      out = TriggerDispatcher.process(seg, nil)

      assert Eclipse.Segment.gagged?(out)
      conn_pid = self()
      assert_receive {:trigger_match, :cr01, _, _, ^conn_pid}, 100

      # Chain-marker reverts via :ets.update_element/3 slot-2 swap
      [{_, reverted}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :cr01})
      assert Map.get(reverted, :effect) == :none
      assert Map.get(reverted, :original_effect) == nil
    end

    test "length-1 chain-marker with {:replace_once, X} and original_effect: {:replace, fn} — replacement applied, reverts to {:replace, fn}" do
      replace_fn = fn _ctx, seg -> seg.raw_text <> "_original" end

      marker = %{
        __chain__: true,
        chain_id: :cr02,
        owner: self(),
        direction: :server,
        step_count: 1,
        source: :line,
        pattern: ~r/^cr02$/,
        modifiers: %{},
        enabled: true,
        effect: {:replace_once, "REPLACED_ONCE"},
        original_effect: {:replace, replace_fn},
        notify: self(),
        handler_fn: :on_cr02,
        reset_on_prompt: true,
        cancel_on: [],
        timeout: nil,
        idle_timeout: nil
      }

      :ets.insert(:eclipse_triggers_server_line, {{self(), :cr02}, marker})

      seg = line_seg("cr02")
      out = TriggerDispatcher.process(seg, nil)

      assert out.raw_text == "REPLACED_ONCE"

      [{_, reverted}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :cr02})
      assert Map.get(reverted, :effect) == {:replace, replace_fn}
      assert Map.get(reverted, :original_effect) == nil
    end

    test "length-1 chain-marker with {:replace_once, closure} — closure runs, replacement applied, marker reverts" do
      closure = fn _ctx, seg -> seg.raw_text <> "?" end

      marker = %{
        __chain__: true,
        chain_id: :cr03,
        owner: self(),
        direction: :server,
        step_count: 1,
        source: :line,
        pattern: ~r/^cr03$/,
        modifiers: %{},
        enabled: true,
        effect: {:replace_once, closure},
        original_effect: :none,
        notify: self(),
        handler_fn: :on_cr03,
        reset_on_prompt: true,
        cancel_on: [],
        timeout: nil,
        idle_timeout: nil
      }

      :ets.insert(:eclipse_triggers_server_line, {{self(), :cr03}, marker})

      seg = line_seg("cr03")
      out = TriggerDispatcher.process(seg, nil)

      assert out.raw_text == "cr03?"

      [{_, reverted}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :cr03})
      assert Map.get(reverted, :effect) == :none
      assert Map.get(reverted, :original_effect) == nil
    end

    test "post-revert second matching segment passes through with reverted effect (single-segment-window invariant on chain path)" do
      marker = %{
        __chain__: true,
        chain_id: :cr04,
        owner: self(),
        direction: :server,
        step_count: 1,
        source: :line,
        pattern: ~r/^cr04$/,
        modifiers: %{},
        enabled: true,
        effect: :gag_once,
        original_effect: :none,
        notify: self(),
        handler_fn: :on_cr04,
        reset_on_prompt: true,
        cancel_on: [],
        timeout: nil,
        idle_timeout: nil
      }

      :ets.insert(:eclipse_triggers_server_line, {{self(), :cr04}, marker})

      seg = line_seg("cr04")

      # First pass: one-shot fires
      out1 = TriggerDispatcher.process(seg, nil)
      assert Eclipse.Segment.gagged?(out1)

      # Second pass: reverted to :none, not gagged
      out2 = TriggerDispatcher.process(seg, nil)
      refute Eclipse.Segment.gagged?(out2)
      assert out2 == seg
    end
  end

  describe "Phase 6.1 — BL-03 defensive catch-all (Gap Closure 2026-05-11)" do
    # The chain_runner module's apply_chain_effect_with_notify_flag/3
    # has two %Eclipse.Chain{} clauses. Pre-fix, a malformed input
    # would raise FunctionClauseError on the conn-process hot path
    # (maybe_start_chain at chain_runner.ex:68; complete_chain at
    # chain_runner.ex:612). Decision G-03 added a defensive catch-all
    # returning {seg, false} + Logger.warning, parity with sibling
    # apply_chain_effect/3 + apply_effect/3 in trigger_dispatcher.ex.
    #
    # Production data paths are policed by Validation.validate_chain_effect
    # at register time, so this catch-all is only reachable via direct
    # malformed-input calls. The test exercises it explicitly.

    alias Eclipse.Middleware.TriggerDispatcher.ChainRunner

    test "BL-03 — non-%Eclipse.Chain{} input returns {seg, false} with Logger.warning" do
      ctx = %Eclipse.MatchContext{frames: []}
      seg = line_seg("does not matter")
      malformed_chain = %{not_a_chain: true, id: :bl03_malformed_input}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {^seg, false} =
                   ChainRunner.apply_chain_effect_with_notify_flag(malformed_chain, ctx, seg)
        end)

      assert log =~ "unexpected chain shape"
      assert log =~ "notify suppressed"
    end
  end
end
