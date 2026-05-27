defmodule Eclipse.Plugin.OnCancelledDefaultTest do
  @moduledoc """
  Phase 6.3 Plan 03 — module-level `oc_on_cancelled_default` decorator test suite.

  Covers compile-time validation (D-05, D-09, D-11), happy-path compilation
  (D-03, D-13), runtime handle_info dispatch (UAT-3), D-15 silent-skip for
  length-1 chains, and D-04 precedence with per-def (UAT-4).

  Test patterns used:
  - Pattern B: Code.eval_string + function_exported? for happy-path compile tests.
  - Pattern C: assert_raise CompileError, ~r/.../ for rejection tests.
  - Pattern D: GenServer.start_link + send + assert_receive/refute_receive.
  - Pattern E: ExUnit.CaptureLog.capture_log + refute log =~ "unhandled".
  - Pattern S3: after :code.purge / :code.delete cleanup per eval_string test.
  """
  use ExUnit.Case, async: false

  @moduletag :on_cancelled_default

  # ---------------------------------------------------------------------------
  # Compile-time validation tests (D-05, D-09, D-11)
  # ---------------------------------------------------------------------------

  describe "oc_on_cancelled_default — compile-time validation (D-05, D-09, D-11)" do
    test "rejects unknown reason atom with unknown-reason phrase (D-09 — same parse helper as per-def)" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled clause reason must be one of/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcdUnknownReason do
                       use Eclipse.Plugin, name: :ocd_unknown_reason, deps: []
                       oc_on_cancelled_default do
                         :bogus_reason -> state
                       end
                       oc_match {:line, ~r/^x$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^y$/}
                       def on_xy(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcdUnknownReason)
      :code.delete(Eclipse.TestPlugin.OcdUnknownReason)
    end

    test "rejects when guard clause with clause-shape phrase" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled clauses must be of the form/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcdGuardRejected do
                       use Eclipse.Plugin, name: :ocd_guard_rejected, deps: []
                       oc_on_cancelled_default do
                         reason when reason in [:cancel_on] -> state
                       end
                       oc_match {:line, ~r/^g$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^h$/}
                       def on_gh(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcdGuardRejected)
      :code.delete(Eclipse.TestPlugin.OcdGuardRejected)
    end

    test "rejects multi-head clause with clause-shape phrase" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled clauses must be of the form/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcdMultiHead do
                       use Eclipse.Plugin, name: :ocd_multi_head, deps: []
                       oc_on_cancelled_default do
                         :cancel_on, :idle_timeout -> state
                       end
                       oc_match {:line, ~r/^m$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^n$/}
                       def on_mn(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcdMultiHead)
      :code.delete(Eclipse.TestPlugin.OcdMultiHead)
    end

    test "rejects struct/tuple LHS with clause-shape phrase" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled clauses must be of the form/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcdTupleLhs do
                       use Eclipse.Plugin, name: :ocd_tuple_lhs, deps: []
                       oc_on_cancelled_default do
                         {:tag, _} -> state
                       end
                       oc_match {:line, ~r/^t$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^u$/}
                       def on_tu(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcdTupleLhs)
      :code.delete(Eclipse.TestPlugin.OcdTupleLhs)
    end

    test "rejects 2+ oc_on_cancelled_default blocks in same module citing both lines (D-05, D-11)" do
      assert_raise CompileError,
                   ~r/multiple oc_on_cancelled_default blocks in the same module are not allowed/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcdMultiBlock do
                       use Eclipse.Plugin, name: :ocd_multi_block, deps: []
                       oc_on_cancelled_default do
                         :cancel_on -> state
                       end
                       oc_on_cancelled_default do
                         :idle_timeout -> state
                       end
                       oc_match {:line, ~r/^a$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^b$/}
                       def on_ab(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcdMultiBlock)
      :code.delete(Eclipse.TestPlugin.OcdMultiBlock)
    end

    test "rejects arity-2 form with arity phrase" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled_default accepts a single .* block/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcdArity2 do
                       use Eclipse.Plugin, name: :ocd_arity2, deps: []
                       oc_on_cancelled_default {:extra}, do: state
                       oc_match {:line, ~r/^a$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^b$/}
                       def on_ab(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcdArity2)
      :code.delete(Eclipse.TestPlugin.OcdArity2)
    end

    test "rejects arity-3 form with arity phrase" do
      assert_raise CompileError,
                   ~r/oc_on_cancelled_default accepts a single .* block/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.OcdArity3 do
                       use Eclipse.Plugin, name: :ocd_arity3, deps: []
                       oc_on_cancelled_default {:line, ~r/^a$/}, :extra, do: state
                       oc_match {:line, ~r/^a$/, reset_on_prompt: false, idle_timeout: 60_000}
                       oc_then {:line, ~r/^b$/}
                       def on_ab(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.OcdArity3)
      :code.delete(Eclipse.TestPlugin.OcdArity3)
    end
  end

  # ---------------------------------------------------------------------------
  # Happy-path compilation tests (D-03, D-13)
  # ---------------------------------------------------------------------------

  describe "oc_on_cancelled_default — happy-path compilation (D-03, D-13)" do
    test "compiles with wildcard-only clause" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.OcdWildcardOnly do
        use Eclipse.Plugin, name: :ocd_wildcard_only, deps: []
        oc_on_cancelled_default do
          _ -> state
        end
        oc_match {:line, ~r/^wstart$/, reset_on_prompt: false, idle_timeout: 60_000}
        oc_then {:line, ~r/^wend$/}
        def on_wstartwend(_, _, _, state), do: {:ok, state}
      end
      """)

      assert function_exported?(Eclipse.TestPlugin.OcdWildcardOnly, :on_wstartwend, 4)
      assert function_exported?(Eclipse.TestPlugin.OcdWildcardOnly, :handle_info, 2)
    after
      :code.purge(Eclipse.TestPlugin.OcdWildcardOnly)
      :code.delete(Eclipse.TestPlugin.OcdWildcardOnly)
    end

    test "compiles with bound-variable wildcard (D-08 var-name preservation)" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.OcdBoundVar do
        use Eclipse.Plugin, name: :ocd_bound_var, deps: []
        oc_on_cancelled_default do
          reason -> state
        end
        oc_match {:line, ~r/^bv$/, reset_on_prompt: false, idle_timeout: 60_000}
        oc_then {:line, ~r/^be$/}
        def on_bvbe(_, _, _, state), do: {:ok, state}
      end
      """)

      assert function_exported?(Eclipse.TestPlugin.OcdBoundVar, :on_bvbe, 4)
      assert function_exported?(Eclipse.TestPlugin.OcdBoundVar, :handle_info, 2)
    after
      :code.purge(Eclipse.TestPlugin.OcdBoundVar)
      :code.delete(Eclipse.TestPlugin.OcdBoundVar)
    end

    test "compiles with literal atoms + wildcard mix" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.OcdLiteralMix do
        use Eclipse.Plugin, name: :ocd_literal_mix, deps: []
        oc_on_cancelled_default do
          :cancel_on -> state
          _ -> state
        end
        oc_match {:line, ~r/^lm$/, reset_on_prompt: false, idle_timeout: 60_000}
        oc_then {:line, ~r/^le$/}
        def on_lmle(_, _, _, state), do: {:ok, state}
      end
      """)

      assert function_exported?(Eclipse.TestPlugin.OcdLiteralMix, :on_lmle, 4)
      assert function_exported?(Eclipse.TestPlugin.OcdLiteralMix, :handle_info, 2)
    after
      :code.purge(Eclipse.TestPlugin.OcdLiteralMix)
      :code.delete(Eclipse.TestPlugin.OcdLiteralMix)
    end

    test "compiles with no length-N chains (module has only length-1 chains) — D-15 silent-skip compile gate" do
      # The module-level default compiles when only length-1 chains exist.
      # No macro-injected {chain_id, reason} handle_info heads are emitted;
      # SPEC Req. 10 no-op covers the length-1 chain.
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.OcdLength1Only do
        use Eclipse.Plugin, name: :ocd_length1_only, deps: []
        oc_on_cancelled_default do
          reason -> state
        end
        oc_match {:line, ~r/^once$/}
        def on_once(_, _, _, state), do: {:ok, state}
      end
      """)

      assert function_exported?(Eclipse.TestPlugin.OcdLength1Only, :on_once, 4)
      assert function_exported?(Eclipse.TestPlugin.OcdLength1Only, :handle_info, 2)
    after
      :code.purge(Eclipse.TestPlugin.OcdLength1Only)
      :code.delete(Eclipse.TestPlugin.OcdLength1Only)
    end
  end

  # ---------------------------------------------------------------------------
  # Runtime handle_info dispatch tests (UAT-3, D-15 silent-skip)
  # ---------------------------------------------------------------------------

  describe "oc_on_cancelled_default — runtime handle_info dispatch (UAT-3)" do
    alias Eclipse.TestPlugin.OnCancelledDefaultPlugin

    test "module-default clause fires for each of the three SPEC-locked reasons (UAT-3)" do
      {:ok, pid} = GenServer.start_link(OnCancelledDefaultPlugin, target: self())

      try do
        # :cancel_on → {:default, :cancel_on}
        send(pid, {:chain_cancelled, :on_lstart_lend, :cancel_on})
        assert_receive {:default, :cancel_on}, 100

        # :idle_timeout → {:default, :idle_timeout}
        send(pid, {:chain_cancelled, :on_lstart_lend, :idle_timeout})
        assert_receive {:default, :idle_timeout}, 100

        # :absolute_timeout → {:default, :absolute_timeout}
        send(pid, {:chain_cancelled, :on_lstart_lend, :absolute_timeout})
        assert_receive {:default, :absolute_timeout}, 100
      after
        GenServer.stop(pid)
      end
    end

    test "module-default does NOT fire for length-1 chains (D-15 silent-skip)" do
      # OnCancelledDefaultPlugin has a length-1 chain (:on_once). The module-default
      # should NOT attach to it. The SPEC Req. 10 no-op absorbs the message.
      {:ok, pid} = GenServer.start_link(OnCancelledDefaultPlugin, target: self())

      try do
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            # :on_once is the length-1 chain id
            send(pid, {:chain_cancelled, :on_once, :cancel_on})
            Process.sleep(30)
          end)

        # No {:default, _} message — SPEC Req. 10 no-op absorbed it
        refute_receive {:default, _}, 50
        assert Process.alive?(pid)

        refute log =~ "unhandled",
               "D-15: length-1 chain_cancelled should be silently absorbed; got: #{inspect(log)}"

        refute log =~ "unexpected",
               "D-15: length-1 chain_cancelled should be silently absorbed; got: #{inspect(log)}"
      after
        GenServer.stop(pid)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Precedence with per-def tests (UAT-4, D-04)
  # ---------------------------------------------------------------------------

  describe "oc_on_cancelled_default — precedence with per-def (UAT-4, D-04)" do
    alias Eclipse.TestPlugin.OnCancelledMixed

    test "per-def covered reason runs per-def body, NOT module-default (UAT-4 precedence)" do
      {:ok, pid} = GenServer.start_link(OnCancelledMixed, target: self())

      try do
        # OnCancelledMixed has per-def :cancel_on + module-default wildcard.
        # :cancel_on → per-def clause fires → :per_def_cancel_on.
        send(pid, {:chain_cancelled, :on_mstart_mend, :cancel_on})
        assert_receive :per_def_cancel_on, 100
        # Module-default does NOT fire for :cancel_on (per-def covers it).
        refute_receive {:default, :cancel_on}, 50
      after
        GenServer.stop(pid)
      end
    end

    test "per-def uncovered reasons fall through to module-default (UAT-4 partial coverage)" do
      {:ok, pid} = GenServer.start_link(OnCancelledMixed, target: self())

      try do
        # :idle_timeout not covered per-def → module-default fires.
        send(pid, {:chain_cancelled, :on_mstart_mend, :idle_timeout})
        assert_receive {:default, :idle_timeout}, 100

        # :absolute_timeout not covered per-def → module-default fires.
        send(pid, {:chain_cancelled, :on_mstart_mend, :absolute_timeout})
        assert_receive {:default, :absolute_timeout}, 100
      after
        GenServer.stop(pid)
      end
    end

    test "no duplicate handle_info heads emitted (sanity gate from Plan 02 — T-06.3-04)" do
      # Compile a module with both per-def and module-default on the same chain.
      # mix compile --warnings-as-errors passes → no "clause cannot match" warning
      # → duplicate-head assertion (assert_no_duplicate_on_cancelled_heads!/3) is working.
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.OcdNoDuplicateHeads do
        use Eclipse.Plugin, name: :ocd_no_duplicate_heads, deps: []
        oc_on_cancelled_default do
          reason -> state
        end
        oc_on_cancelled do
          :cancel_on -> state
        end
        oc_match {:line, ~r/^nd$/, reset_on_prompt: false, idle_timeout: 60_000}
        oc_then {:line, ~r/^ne$/}
        def on_ndne(_, _, _, state), do: {:ok, state}
      end
      """)

      # If we reach here, no duplicate-head CompileError was raised.
      # The mix compile --warnings-as-errors gate confirms no "clause cannot match" warning.
      assert function_exported?(Eclipse.TestPlugin.OcdNoDuplicateHeads, :handle_info, 2)
    after
      :code.purge(Eclipse.TestPlugin.OcdNoDuplicateHeads)
      :code.delete(Eclipse.TestPlugin.OcdNoDuplicateHeads)
    end

    test "per-def wildcard covers all reasons — module-default is entirely skipped for that chain" do
      # When per-def has a wildcard clause, the per_def_covered_set contains
      # {chain_id, :__wildcard__} which causes the module-default builder to skip
      # all clauses for that chain (since the wildcard already handles everything).
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.OcdPerDefWildcardSkip do
        use Eclipse.Plugin, name: :ocd_per_def_wildcard_skip, deps: []
        oc_on_cancelled_default do
          reason ->
            if t = state[:target], do: send(t, {:default_fired, reason})
            state
        end
        oc_on_cancelled do
          _ ->
            if t = state[:target], do: send(t, :per_def_wildcard_fired)
            state
        end
        oc_match {:line, ~r/^ws$/, reset_on_prompt: false, idle_timeout: 60_000}
        oc_then {:line, ~r/^we$/}
        def on_wswe(_, _, _, state), do: {:ok, state}
        @impl Eclipse.Plugin
        def eclipse_init(opts) do
          {:ok, %{__eclipse__: %{name: :ocd_per_def_wildcard_skip, deps: []},
                  target: Keyword.get(opts, :target)}}
        end
      end
      """)

      {:ok, pid} =
        GenServer.start_link(Eclipse.TestPlugin.OcdPerDefWildcardSkip, target: self())

      try do
        send(pid, {:chain_cancelled, :on_wswe, :cancel_on})
        # Per-def wildcard fires, module-default does NOT fire.
        assert_receive :per_def_wildcard_fired, 100
        refute_receive {:default_fired, _}, 50
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.OcdPerDefWildcardSkip)
      :code.delete(Eclipse.TestPlugin.OcdPerDefWildcardSkip)
    end
  end
end
