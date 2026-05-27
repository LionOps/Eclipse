defmodule Eclipse.Plugin.OnCancelledTest do
  @moduledoc """
  Phase 6.3 Plan 03 — per-def `oc_on_cancelled` decorator test suite.

  Covers compile-time validation (D-06, D-10, D-15), happy-path compilation
  (D-12, D-14), runtime handle_info dispatch (UAT-1, UAT-2), D-08 var-name
  preservation, D-07 ordering, and backward compatibility (UAT-6, D-17).

  Test patterns used:
  - Pattern B: Code.eval_string + function_exported? for happy-path compile tests.
  - Pattern C: assert_raise CompileError, ~r/.../ for rejection tests.
  - Pattern D: GenServer.start_link + send + assert_receive/refute_receive.
  - Pattern E: ExUnit.CaptureLog.capture_log + refute log =~ "unhandled".
  - Pattern S3: after :code.purge / :code.delete cleanup per eval_string test.
  """
  use ExUnit.Case, async: false

  @moduletag :on_cancelled

  # ---------------------------------------------------------------------------
  # Compile-time validation tests (D-06, D-10, D-15)
  # ---------------------------------------------------------------------------

  describe "oc_on_cancelled — compile-time validation (D-06, D-10, D-15)" do
    # UAT-5: compile-time rejection surfaces

    test "rejects unknown reason atom with 'oc_on_cancelled clause reason must be one of' (D-06)" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled clause reason must be one of/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcUnknownReason do
                       use Eclipse.Plugin, name: :oc_unknown_reason, deps: []
                       oc_on_cancelled do
                         :bogus -> state
                       end
                       oc_match {:line, ~r/^x$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^y$/}
                       def on_xy(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcUnknownReason)
      :code.delete(Eclipse.TestPlugin.OcUnknownReason)
    end

    test "rejects :badatom unknown reason with unknown-reason phrase (D-06 — second atom)" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled clause reason must be one of/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcUnknownReason2 do
                       use Eclipse.Plugin, name: :oc_unknown_reason2, deps: []
                       oc_on_cancelled do
                         :some_other_reason -> state
                       end
                       oc_match {:line, ~r/^p$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^q$/}
                       def on_pq(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcUnknownReason2)
      :code.delete(Eclipse.TestPlugin.OcUnknownReason2)
    end

    test "rejects when guard clause with clause-shape phrase (D-06 guard rejection)" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled clauses must be of the form/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcGuardRejected do
                       use Eclipse.Plugin, name: :oc_guard_rejected, deps: []
                       oc_on_cancelled do
                         reason when reason == :cancel_on -> state
                       end
                       oc_match {:line, ~r/^g$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^h$/}
                       def on_gh(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcGuardRejected)
      :code.delete(Eclipse.TestPlugin.OcGuardRejected)
    end

    test "rejects multi-head clause (comma-separated) with clause-shape phrase" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled clauses must be of the form/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcMultiHead do
                       use Eclipse.Plugin, name: :oc_multi_head, deps: []
                       oc_on_cancelled do
                         :cancel_on, :idle_timeout -> state
                       end
                       oc_match {:line, ~r/^m$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^n$/}
                       def on_mn(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcMultiHead)
      :code.delete(Eclipse.TestPlugin.OcMultiHead)
    end

    test "rejects tuple LHS pattern with clause-shape phrase" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled clauses must be of the form/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcTupleLhs do
                       use Eclipse.Plugin, name: :oc_tuple_lhs, deps: []
                       oc_on_cancelled do
                         {:tag, _} -> state
                       end
                       oc_match {:line, ~r/^t$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^u$/}
                       def on_tu(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcTupleLhs)
      :code.delete(Eclipse.TestPlugin.OcTupleLhs)
    end

    test "rejects 2+ oc_on_cancelled blocks above same def with multi-block phrase citing both lines (D-10)" do
      assert_raise CompileError,
                   ~r/multiple oc_on_cancelled blocks above the same def are not allowed/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcMultiBlock do
                       use Eclipse.Plugin, name: :oc_multi_block, deps: []
                       oc_on_cancelled do
                         :cancel_on -> state
                       end
                       oc_on_cancelled do
                         :idle_timeout -> state
                       end
                       oc_match {:line, ~r/^a$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^b$/}
                       def on_ab(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcMultiBlock)
      :code.delete(Eclipse.TestPlugin.OcMultiBlock)
    end

    test "rejects oc_on_cancelled above length-1 chain with length-N-required phrase (D-15)" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled requires length-N chain/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcLength1Rejected do
                       use Eclipse.Plugin, name: :oc_length1_rejected, deps: []
                       oc_on_cancelled do
                         :cancel_on -> state
                       end
                       oc_match {:line, ~r/^z$/}
                       def on_z(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcLength1Rejected)
      :code.delete(Eclipse.TestPlugin.OcLength1Rejected)
    end

    test "rejects arity-2 form with arity phrase (UAT-5)" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled accepts a single .* block/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcArity2 do
                       use Eclipse.Plugin, name: :oc_arity2, deps: []
                       oc_on_cancelled {:extra}, do: state
                       oc_match {:line, ~r/^a$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^b$/}
                       def on_ab(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcArity2)
      :code.delete(Eclipse.TestPlugin.OcArity2)
    end

    test "rejects arity-3 form with arity phrase" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled accepts a single .* block/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcArity3 do
                       use Eclipse.Plugin, name: :oc_arity3, deps: []
                       oc_on_cancelled {:line, ~r/^a$/}, :extra, do: state
                       oc_match {:line, ~r/^a$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^b$/}
                       def on_ab(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcArity3)
      :code.delete(Eclipse.TestPlugin.OcArity3)
    end

    # IN-02 gap closure: arity-1 with a non-`do:` argument should raise a
    # friendly CompileError (citing the arity phrase) rather than a generic
    # FunctionClauseError. Without the catch-all clause, the macro emitted
    # `(FunctionClauseError) no function clause matching in
    # Eclipse.Plugin.oc_on_cancelled/1` which is unhelpful.
    test "rejects arity-1 with non-`do:` argument with arity phrase (IN-02)" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled accepts a single .* block.*non-`do:` argument/s,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcArity1Bad do
                       use Eclipse.Plugin, name: :oc_arity1_bad, deps: []
                       oc_on_cancelled :cancel_on
                       oc_match {:line, ~r/^a$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^b$/}
                       def on_ab(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcArity1Bad)
      :code.delete(Eclipse.TestPlugin.OcArity1Bad)
    end

    # IN-03 gap closure: empty `do end` block should raise the targeted
    # "do block must not be empty" message. `do end` lowers to
    # {:__block__, [], []}, which previously fell through to the generic
    # clause-shape error. Now redirected to the empty-block branch.
    test "rejects empty `do end` block with 'do block must not be empty' phrase (IN-03)" do
      assert_raise CompileError,
                   ~r/do.*block must not be empty/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcEmptyBlock do
                       use Eclipse.Plugin, name: :oc_empty_block, deps: []
                       oc_on_cancelled do
                       end
                       oc_match {:line, ~r/^a$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^b$/}
                       def on_ab(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcEmptyBlock)
      :code.delete(Eclipse.TestPlugin.OcEmptyBlock)
    end

    # IN-03 mirror: same friendly error for oc_on_cancelled_default with an
    # empty `do end` block.
    test "rejects oc_on_cancelled_default empty `do end` block with 'do block must not be empty' phrase (IN-03)" do
      assert_raise CompileError,
                   ~r/do.*block must not be empty/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcDefaultEmptyBlock do
                       use Eclipse.Plugin, name: :oc_default_empty_block, deps: []
                       oc_on_cancelled_default do
                       end
                       oc_match {:line, ~r/^a$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^b$/}
                       def on_ab(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcDefaultEmptyBlock)
      :code.delete(Eclipse.TestPlugin.OcDefaultEmptyBlock)
    end

    # IN-02 mirror: same friendly error for oc_on_cancelled_default/1 with a
    # non-`do:` argument.
    test "rejects oc_on_cancelled_default arity-1 with non-`do:` argument with arity phrase (IN-02)" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled_default accepts a single .* block.*non-`do:` argument/s,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcDefaultArity1Bad do
                       use Eclipse.Plugin, name: :oc_default_arity1_bad, deps: []
                       oc_on_cancelled_default :cancel_on
                       oc_match {:line, ~r/^a$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^b$/}
                       def on_ab(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcDefaultArity1Bad)
      :code.delete(Eclipse.TestPlugin.OcDefaultArity1Bad)
    end

    # CR-01 gap closure: orphan oc_on_cancelled above a plain def with no oc_match chain root.
    test "rejects oc_on_cancelled above a def with no oc_match chain root with orphan phrase (CR-01)" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled.*no `oc_match` chain root/s,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcOrphan do
                       use Eclipse.Plugin, name: :oc_orphan, deps: []

                       oc_on_cancelled do
                         :cancel_on -> state
                       end
                       def some_non_chain_function(_arg), do: :foo

                       oc_match {:line, ~r/^a$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^b$/}
                       def on_ab(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcOrphan)
      :code.delete(Eclipse.TestPlugin.OcOrphan)
    end

    # CR-02 gap closure: bare identifier matching a SPEC-locked atom name should produce
    # a targeted "did you mean :atom?" hint rather than the generic "complex patterns" error.
    test "rejects bare identifier matching SPEC-locked atom with 'did you mean :cancel_on' hint (CR-02)" do
      assert_raise CompileError,
                   ~r/did you mean.*:cancel_on/s,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcBareLocked do
                       use Eclipse.Plugin, name: :oc_bare_locked, deps: []

                       oc_on_cancelled do
                         cancel_on -> state
                       end
                       oc_match {:line, ~r/^x$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^y$/}
                       def on_xy(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcBareLocked)
      :code.delete(Eclipse.TestPlugin.OcBareLocked)
    end

    # WR-02 (review iter 2): rejecting `state` as the reason variable name.
    # Without the rejection the emitted def head `def handle_info({:chain_cancelled, _, state}, var!(state))`
    # treats the two `state` positions as an implicit pin — the clause only
    # matches when reason == state map, which is never. The validator must
    # surface this at compile time so the silent dead-code path is avoided.
    test "rejects bare identifier `state` as reason variable with unreachable-handler error (WR-02)" do
      assert_raise CompileError,
                   ~r/must not be named `state`.*unreachable/s,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcStateShadow do
                       use Eclipse.Plugin, name: :oc_state_shadow, deps: []

                       oc_on_cancelled do
                         state -> state
                       end
                       oc_match {:line, ~r/^x$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^y$/}
                       def on_xy(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcStateShadow)
      :code.delete(Eclipse.TestPlugin.OcStateShadow)
    end
  end

  # ---------------------------------------------------------------------------
  # Happy-path compilation tests (D-12, D-14)
  # ---------------------------------------------------------------------------

  describe "oc_on_cancelled — happy-path compilation (D-12, D-14)" do
    test "compiles with all three SPEC-locked reasons" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.OcAllThreeReasons do
        use Eclipse.Plugin, name: :oc_all_three_reasons, deps: []
        oc_on_cancelled do
          :cancel_on -> state
          :idle_timeout -> state
          :absolute_timeout -> state
        end
        oc_match {:line, ~r/^start$/, reset_on_prompt: false, idle_timeout: 60_000}
        oc_then {:line, ~r/^done$/}
        def on_startdone(_, _, _, state), do: {:ok, state}
      end
      """)

      assert function_exported?(Eclipse.TestPlugin.OcAllThreeReasons, :on_startdone, 4)
      assert function_exported?(Eclipse.TestPlugin.OcAllThreeReasons, :handle_info, 2)
    after
      :code.purge(Eclipse.TestPlugin.OcAllThreeReasons)
      :code.delete(Eclipse.TestPlugin.OcAllThreeReasons)
    end

    test "compiles with wildcard-only form (D-06 wildcard)" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.OcWildcardOnly do
        use Eclipse.Plugin, name: :oc_wildcard_only, deps: []
        oc_on_cancelled do
          _ -> state
        end
        oc_match {:line, ~r/^wstart$/, reset_on_prompt: false, idle_timeout: 60_000}
        oc_then {:line, ~r/^wend$/}
        def on_wstartwend(_, _, _, state), do: {:ok, state}
      end
      """)

      assert function_exported?(Eclipse.TestPlugin.OcWildcardOnly, :on_wstartwend, 4)
      assert function_exported?(Eclipse.TestPlugin.OcWildcardOnly, :handle_info, 2)
    after
      :code.purge(Eclipse.TestPlugin.OcWildcardOnly)
      :code.delete(Eclipse.TestPlugin.OcWildcardOnly)
    end

    test "compiles with bound-variable wildcard (D-08 var-name preservation)" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.OcBoundVar do
        use Eclipse.Plugin, name: :oc_bound_var, deps: []
        oc_on_cancelled do
          reason -> state
        end
        oc_match {:line, ~r/^bstart$/, reset_on_prompt: false, idle_timeout: 60_000}
        oc_then {:line, ~r/^bend$/}
        def on_bstartsend(_, _, _, state), do: {:ok, state}
      end
      """)

      assert function_exported?(Eclipse.TestPlugin.OcBoundVar, :on_bstartsend, 4)
      assert function_exported?(Eclipse.TestPlugin.OcBoundVar, :handle_info, 2)
    after
      :code.purge(Eclipse.TestPlugin.OcBoundVar)
      :code.delete(Eclipse.TestPlugin.OcBoundVar)
    end

    test "compiles with mixed literal + wildcard (D-07 ordering)" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.OcMixedOrder do
        use Eclipse.Plugin, name: :oc_mixed_order, deps: []
        oc_on_cancelled do
          :cancel_on -> state
          _ -> state
        end
        oc_match {:line, ~r/^mstart2$/, reset_on_prompt: false, idle_timeout: 60_000}
        oc_then {:line, ~r/^mend2$/}
        def on_mstart2mend2(_, _, _, state), do: {:ok, state}
      end
      """)

      assert function_exported?(Eclipse.TestPlugin.OcMixedOrder, :on_mstart2mend2, 4)
      assert function_exported?(Eclipse.TestPlugin.OcMixedOrder, :handle_info, 2)
    after
      :code.purge(Eclipse.TestPlugin.OcMixedOrder)
      :code.delete(Eclipse.TestPlugin.OcMixedOrder)
    end
  end

  # ---------------------------------------------------------------------------
  # Runtime handle_info dispatch tests (UAT-1, UAT-2, D-07, D-08)
  # ---------------------------------------------------------------------------

  describe "oc_on_cancelled — runtime handle_info dispatch (UAT-1, UAT-2)" do
    alias Eclipse.TestPlugin.OnCancelledLengthN

    test "each of the three SPEC-locked reasons routes to its matching per-def clause (UAT-1)" do
      {:ok, pid} = GenServer.start_link(OnCancelledLengthN, target: self())

      try do
        # :cancel_on → :per_def_cancel_on
        send(pid, {:chain_cancelled, :on_begin_end, :cancel_on})
        assert_receive :per_def_cancel_on, 100

        # :idle_timeout → :per_def_idle_timeout
        send(pid, {:chain_cancelled, :on_begin_end, :idle_timeout})
        assert_receive :per_def_idle_timeout, 100

        # :absolute_timeout → :per_def_absolute_timeout
        send(pid, {:chain_cancelled, :on_begin_end, :absolute_timeout})
        assert_receive :per_def_absolute_timeout, 100
      after
        GenServer.stop(pid)
      end
    end

    test "absent reason coverage falls through to SPEC Req. 10 no-op (UAT-2)" do
      # Inline fixture with ONLY :cancel_on covered — no module-default.
      # Sending :idle_timeout should be silently absorbed.
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.OcPartialCoverage do
        use Eclipse.Plugin, name: :oc_partial_coverage, deps: []
        oc_on_cancelled do
          :cancel_on ->
            if t = state[:target], do: send(t, :per_def_cancel_on)
            state
        end
        oc_match {:line, ~r/^ps$/, reset_on_prompt: false, idle_timeout: 60_000}
        oc_then {:line, ~r/^pe$/}
        def on_pspe(_, _, _, state), do: {:ok, state}
        @impl Eclipse.Plugin
        def eclipse_init(opts) do
          {:ok, %{__eclipse__: %{name: :oc_partial_coverage, deps: []},
                  target: Keyword.get(opts, :target)}}
        end
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.OcPartialCoverage, target: self())

      try do
        # :idle_timeout not covered → SPEC Req. 10 no-op → no message to test process
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            send(pid, {:chain_cancelled, :on_pspe, :idle_timeout})
            Process.sleep(30)
          end)

        # WR-03 (review iter 2): targeted refutes for each per-def discriminator
        # this test cares about, not `refute_receive _, 50`. The wildcard form
        # fires on ANY incidental message (Registry notifications, :DOWN,
        # OTP :EXIT, etc.) and produces spurious failures. The intent is
        # specifically "the SPEC Req. 10 no-op silently absorbs the unmatched
        # :idle_timeout, so no `:per_def_*` discriminator arrives".
        refute_receive :per_def_cancel_on, 50
        refute_receive :per_def_idle_timeout, 50
        refute_receive :per_def_absolute_timeout, 50
        assert Process.alive?(pid)

        refute log =~ "unhandled",
               "SPEC Req. 10 no-op should absorb silently; got: #{inspect(log)}"

        refute log =~ "unexpected",
               "SPEC Req. 10 no-op should absorb silently; got: #{inspect(log)}"
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.OcPartialCoverage)
      :code.delete(Eclipse.TestPlugin.OcPartialCoverage)
    end

    test "bound-variable wildcard binds to message reason (D-08)" do
      # Fixture with bound-variable wildcard forwarding the reason atom.
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.OcBoundVarRuntime do
        use Eclipse.Plugin, name: :oc_bound_var_runtime, deps: []
        oc_on_cancelled do
          reason ->
            if t = state[:target], do: send(t, {:wildcard_reason, reason})
            state
        end
        oc_match {:line, ~r/^bvr$/, reset_on_prompt: false, idle_timeout: 60_000}
        oc_then {:line, ~r/^bve$/}
        def on_bvrbve(_, _, _, state), do: {:ok, state}
        @impl Eclipse.Plugin
        def eclipse_init(opts) do
          {:ok, %{__eclipse__: %{name: :oc_bound_var_runtime, deps: []},
                  target: Keyword.get(opts, :target)}}
        end
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.OcBoundVarRuntime, target: self())

      try do
        send(pid, {:chain_cancelled, :on_bvrbve, :absolute_timeout})
        assert_receive {:wildcard_reason, :absolute_timeout}, 100
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.OcBoundVarRuntime)
      :code.delete(Eclipse.TestPlugin.OcBoundVarRuntime)
    end

    test "literal-atom clause is NOT shadowed by a wildcard authored before it (D-07 ordering)" do
      # Fixture with wildcard first, then :cancel_on literal.
      # The macro reorders: literal-atom first, wildcard last.
      # So :cancel_on → literal clause fires → :literal_run NOT :wildcard_run.
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.OcD07Ordering do
        use Eclipse.Plugin, name: :oc_d07_ordering, deps: []
        oc_on_cancelled do
          _ ->
            if t = state[:target], do: send(t, :wildcard_run)
            state
          :cancel_on ->
            if t = state[:target], do: send(t, :literal_run)
            state
        end
        oc_match {:line, ~r/^os$/, reset_on_prompt: false, idle_timeout: 60_000}
        oc_then {:line, ~r/^oe$/}
        def on_osoe(_, _, _, state), do: {:ok, state}
        @impl Eclipse.Plugin
        def eclipse_init(opts) do
          {:ok, %{__eclipse__: %{name: :oc_d07_ordering, deps: []},
                  target: Keyword.get(opts, :target)}}
        end
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.OcD07Ordering, target: self())

      try do
        send(pid, {:chain_cancelled, :on_osoe, :cancel_on})
        # D-07: literal-atom clause emitted first → :cancel_on hits literal clause
        assert_receive :literal_run, 100
        refute_receive :wildcard_run, 50
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.OcD07Ordering)
      :code.delete(Eclipse.TestPlugin.OcD07Ordering)
    end

    test "wildcard clause fires for a reason not covered by a literal clause" do
      # When :idle_timeout is sent and only :cancel_on + wildcard exist,
      # the wildcard clause fires (it covers the gap).
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.OcWildcardGap do
        use Eclipse.Plugin, name: :oc_wildcard_gap, deps: []
        oc_on_cancelled do
          :cancel_on ->
            if t = state[:target], do: send(t, :literal_run)
            state
          _ ->
            if t = state[:target], do: send(t, :wildcard_run)
            state
        end
        oc_match {:line, ~r/^wg$/, reset_on_prompt: false, idle_timeout: 60_000}
        oc_then {:line, ~r/^wge$/}
        def on_wgwge(_, _, _, state), do: {:ok, state}
        @impl Eclipse.Plugin
        def eclipse_init(opts) do
          {:ok, %{__eclipse__: %{name: :oc_wildcard_gap, deps: []},
                  target: Keyword.get(opts, :target)}}
        end
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.OcWildcardGap, target: self())

      try do
        send(pid, {:chain_cancelled, :on_wgwge, :idle_timeout})
        assert_receive :wildcard_run, 100
        refute_receive :literal_run, 50
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.OcWildcardGap)
      :code.delete(Eclipse.TestPlugin.OcWildcardGap)
    end
  end

  # ---------------------------------------------------------------------------
  # Backward compatibility (UAT-6, D-17)
  # ---------------------------------------------------------------------------

  describe "oc_on_cancelled — backward compatibility with hand-written handle_info (UAT-6, D-17)" do
    test "hand-written handle_info({:chain_cancelled, ...}) clause matches AHEAD of macro-injected clause" do
      # D-17: author-defined handle_info clauses match BEFORE the macro-injected
      # ones because they live in the module body and compile before __before_compile__/1
      # appends the generated clauses. This test verifies the hand-written clause
      # fires and the macro-injected oc_on_cancelled clause does NOT fire for the
      # same chain_id + reason combination.
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.OcD17BackwardCompat do
        use Eclipse.Plugin, name: :oc_d17_backward_compat, deps: []

        # Hand-written clause — should match FIRST for :my_chain + :cancel_on.
        @impl GenServer
        def handle_info({:chain_cancelled, :my_chain, :cancel_on}, state) do
          if t = state[:target], do: send(t, :hand_written_matched)
          {:noreply, state}
        end

        # Macro decorator — should NOT fire for :cancel_on (hand-written clause wins).
        oc_on_cancelled do
          :cancel_on ->
            if t = state[:target], do: send(t, :macro_injected_matched)
            state
        end

        oc_match {:line, ~r/^hws$/, reset_on_prompt: false, idle_timeout: 60_000}
        oc_then {:line, ~r/^hwe$/}
        def on_my_chain(_, _, _, state), do: {:ok, state}

        @impl Eclipse.Plugin
        def eclipse_init(opts) do
          {:ok, %{__eclipse__: %{name: :oc_d17_backward_compat, deps: []},
                  target: Keyword.get(opts, :target)}}
        end
      end
      """)

      {:ok, pid} =
        GenServer.start_link(Eclipse.TestPlugin.OcD17BackwardCompat, target: self())

      try do
        send(pid, {:chain_cancelled, :my_chain, :cancel_on})
        # Hand-written clause fires first
        assert_receive :hand_written_matched, 100
        # Macro-injected clause does NOT fire
        refute_receive :macro_injected_matched, 50
        assert Process.alive?(pid)
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.OcD17BackwardCompat)
      :code.delete(Eclipse.TestPlugin.OcD17BackwardCompat)
    end

    test "existing Phase 6.1 ChainCancelOn fixture compiles and handles chain_cancelled unchanged (D-17)" do
      # D-17 / UAT-6 regression: the existing hand-written-clause fixtures from
      # Phase 6.1 must still work. ChainCancelOn uses a hand-written handle_info
      # clause; oc_on_cancelled does NOT appear in that fixture. Verifies that
      # Plan 02's splice does not break non-decorator plugins.
      {:ok, pid} =
        GenServer.start_link(Eclipse.TestPlugin.ChainCancelOn, target: self())

      try do
        send(pid, {:chain_cancelled, :on_vortex, :cancel_on})
        assert_receive {:chain_cancelled_observed, :cancel_on}, 100
        assert Process.alive?(pid)
      after
        GenServer.stop(pid)
      end
    end
  end
end
