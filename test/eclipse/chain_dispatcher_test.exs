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
  defp assign_step_names(steps) do
    {assigned, _counts} =
      Enum.map_reduce(steps, %{first?: true}, fn step, acc ->
        cond do
          step.step_name != nil ->
            {step, acc}

          acc.first? ->
            {%{step | step_name: :match}, %{acc | first?: false}}

          true ->
            kind = step.kind
            n = Map.get(acc, kind, 0) + 1
            {%{step | step_name: :"#{kind}_#{n}"}, Map.put(acc, kind, n)}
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
      notify: Keyword.get(opts, :notify, self())
    }

    {:ok, _} = Eclipse.Triggers.register_chain(chain)
    chain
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

      wait_until = fn fun ->
        Enum.reduce_while(1..50, nil, fn _, _ ->
          if fun.(), do: {:halt, :ok}, else: {:cont, Process.sleep(10)}
        end)
      end

      # Cursor row for {conn_pid, owner_pid, :hi04_down} must exist now.
      assert :ok =
               wait_until.(fn ->
                 :ets.match(:eclipse_chain_cursors, {{conn_pid, owner_pid, :hi04_down}, :_, :_}) !=
                   []
               end)

      # Kill the owner — HI-04 cursor sweep must run as part of :DOWN.
      Process.exit(owner_pid, :kill)

      assert :ok =
               wait_until.(fn ->
                 :ets.match(:eclipse_chain_cursors, {{conn_pid, owner_pid, :hi04_down}, :_, :_}) ==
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

      wait_until = fn fun ->
        Enum.reduce_while(1..50, nil, fn _, _ ->
          if fun.(), do: {:halt, :ok}, else: {:cont, Process.sleep(10)}
        end)
      end

      assert :ok =
               wait_until.(fn ->
                 :ets.match(
                   :eclipse_chain_cursors,
                   {{conn_pid, self(), :hi04_unregister}, :_, :_}
                 ) != []
               end)

      :ok = Eclipse.Triggers.unregister(:hi04_unregister, self())

      # Cursor row swept synchronously inside the unregister handle_call.
      assert :ets.match(
               :eclipse_chain_cursors,
               {{conn_pid, self(), :hi04_unregister}, :_, :_}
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
      wait_until = fn fun ->
        Enum.reduce_while(1..50, nil, fn _, _ ->
          if fun.(), do: {:halt, :ok}, else: {:cont, Process.sleep(10)}
        end)
      end

      assert :ok = wait_until.(fn -> TriggerDispatcher.count_cursors() == 1 end)

      # Kill the conn pid — :DOWN handler must drop the cursor + decrement counter.
      Process.exit(conn_pid, :kill)

      assert :ok = wait_until.(fn -> TriggerDispatcher.count_cursors() == 0 end)
    end
  end
end
