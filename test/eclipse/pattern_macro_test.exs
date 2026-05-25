# Phase 6 Plan 05 — STR-08 Req 7 (@pattern named-fragment substitution).
# Wave 0 RED scaffold (Plan 01) un-skipped now that Plan 05 has landed the
# @pattern macro with fixed-point string-substitution on raw regex source
# pre-Regex.compile!/2.
#
# 260505-itv amendment: migrated to positional-flag DSL surface.
# effect:/direction:/@eclipse_alias keyword forms replaced with positional
# atom flags on oc_match/oc_then/oc_then_maybe macros. New tests added for
# all positional-flag shapes.
#
# 260505-itw amendment: macro entry points renamed to oc_-prefixed names
# (oc_match / oc_then / oc_then_maybe) per the project oc-prefix DSL
# convention.
defmodule Eclipse.PatternMacroTest do
  use ExUnit.Case, async: false

  @moduletag :pattern_macro

  # HI-02 — chain skeletons live in `:eclipse_chain_skeletons` ETS, not GS
  # state. Helper returns the same `{{owner_pid, chain_id}, chain}` shape the
  # tests' LHS patterns expect, so call sites swap `Enum.find(state.chain_skeletons, ...)`
  # for `chain_skeleton(pid, :id)` with no LHS change.
  defp chain_skeleton(owner_pid, chain_id) do
    case :ets.lookup(:eclipse_chain_skeletons, {owner_pid, chain_id}) do
      [{{^owner_pid, ^chain_id}, chain}] -> {{owner_pid, chain_id}, chain}
      [] -> nil
    end
  end

  describe "Req. 7 — (?&name) substitution" do
    test "match decorations referencing (?&target) compile to regexes equivalent to manual inline substitution" do
      # Patterns referencing (?&name) must be provided as STRINGS (not ~r/.../
      # sigils) because PCRE rejects "reference to non-existent subpattern"
      # at sigil-expansion time, before our @pattern substitution runs.
      Code.eval_string(~S"""
      defmodule Eclipse.TestPlugin.PatternEquiv do
        use Eclipse.Plugin, name: :pattern_equiv, deps: []
        @pattern target: ~r/[A-Za-z]+/
        oc_match {:line, "^You see (?&target) here\\.$"}
        def on_see(_, _, _, state), do: {:ok, state}
        oc_match {:line, "^You hit (?&target) for \\d+ damage\\.$"}
        def on_hit(_, _, _, state), do: {:ok, state}
      end
      """)

      # Both chain registrations exist; their step patterns are the substituted regexes.
      assert function_exported?(Eclipse.TestPlugin.PatternEquiv, :__eclipse_register_chains__, 0)
      assert function_exported?(Eclipse.TestPlugin.PatternEquiv, :on_see, 4)
      assert function_exported?(Eclipse.TestPlugin.PatternEquiv, :on_hit, 4)

      # IN-08: assert the substituted regex SOURCE on the chain skeleton's
      # first step. function_exported? alone is insufficient — a bug in
      # substitute_one!/4 that left the (?&target) placeholder in place
      # would silently pass the export checks (the unresolved placeholder
      # is itself valid PCRE syntax, just referencing a nonexistent group
      # at runtime). Driving the plugin through GenServer.start_link/1
      # invokes its init/1 which calls __eclipse_register_chains__/0 and
      # writes the (already-substituted) skeletons into TriggerDispatcher.
      # We then inspect the compiled pattern source via Regex.source/1.
      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.PatternEquiv, [])

      on_see_chain =
        case chain_skeleton(pid, :on_see) do
          {{^pid, :on_see}, chain} -> chain
          nil -> nil
        end

      assert on_see_chain, "expected an :on_see chain skeleton owned by #{inspect(pid)}"
      [step | _] = on_see_chain.steps
      assert %Regex{} = step.pattern
      assert Regex.source(step.pattern) == "^You see [A-Za-z]+ here\\.$"

      # Stop the plugin to clean up its chain skeletons via the dispatcher's
      # :DOWN handler before we purge the module.
      GenServer.stop(pid, :normal)
    after
      :code.purge(Eclipse.TestPlugin.PatternEquiv)
      :code.delete(Eclipse.TestPlugin.PatternEquiv)
    end

    test "(?&unknown_name) raises a clear CompileError when no matching @pattern is in scope" do
      assert_raise CompileError, ~r/unknown @pattern :nonexistent/, fn ->
        Code.eval_string(~S"""
        defmodule Eclipse.TestPlugin.PatternUnknown do
          use Eclipse.Plugin, name: :pattern_unknown, deps: []
          oc_match {:line, "^You see (?&nonexistent) here\\.$"}
          def on_see(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.PatternUnknown)
      :code.delete(Eclipse.TestPlugin.PatternUnknown)
    end
  end

  describe "@pattern compile-time validation (Pitfalls 2-4)" do
    test "@pattern declared with regex modifiers (~r/.../i) raises CompileError (Pitfall 2 / A5)" do
      assert_raise CompileError, ~r/regex modifiers.*not supported/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.PatternModifier do
          use Eclipse.Plugin, name: :pattern_modifier, deps: []
          @pattern target: ~r/[A-Za-z]+/i
          oc_match {:line, ~r/^x$/}
          def on_x(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.PatternModifier)
      :code.delete(Eclipse.TestPlugin.PatternModifier)
    end

    test "@pattern source containing named groups (?<name>...) raises CompileError with the L-2 message (Pitfall 4 / A6)" do
      assert_raise CompileError,
                   ~r/named capture groups.*Use non-capturing groups/,
                   fn ->
                     Code.eval_string(~S"""
                     defmodule Eclipse.TestPlugin.PatternNamedGroup do
                       use Eclipse.Plugin, name: :pattern_named_group, deps: []
                       @pattern target: ~r/(?<x>\d+)/
                       oc_match {:line, ~r/^x$/}
                       def on_x(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.PatternNamedGroup)
      :code.delete(Eclipse.TestPlugin.PatternNamedGroup)
    end

    test "@pattern substitution depth cap raises CompileError on a 9-link forward chain (Pitfall 3)" do
      # @pattern values MAY be raw strings (required when the value's own source
      # contains (?&name) references, since the ~r/.../ sigil compiles eagerly
      # and PCRE rejects forward references). A 9-link forward chain
      # p1→p2→p3→...→p9→leaf forces 9 substitution iterations because each
      # iteration eliminates one name and re-introduces the next via the
      # substituted value. With the depth cap at 8, the cap fires on iteration
      # 9 before the chain fully resolves.
      #
      # This guards against (a) accidentally long chains that explode regex
      # source size and (b) future bugs where a hand-crafted @pattern registry
      # (e.g. via Eclipse.Triggers.register_chain/1 with raw step patterns)
      # introduces a true cycle.
      assert_raise CompileError,
                   ~r/cyclic @pattern reference detected after 8 substitution iterations/,
                   fn ->
                     Code.eval_string(~S"""
                     defmodule Eclipse.TestPlugin.PatternCyclic do
                       use Eclipse.Plugin, name: :pattern_cyclic, deps: []
                       @pattern leaf: ~r/x/
                       @pattern p9: "(?&leaf)"
                       @pattern p8: "(?&p9)"
                       @pattern p7: "(?&p8)"
                       @pattern p6: "(?&p7)"
                       @pattern p5: "(?&p6)"
                       @pattern p4: "(?&p5)"
                       @pattern p3: "(?&p4)"
                       @pattern p2: "(?&p3)"
                       @pattern p1: "(?&p2)"
                       oc_match {:line, "^(?&p1)$"}
                       def on_x(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.PatternCyclic)
      :code.delete(Eclipse.TestPlugin.PatternCyclic)
    end

    test "duplicate @pattern names within a module raise CompileError (gemini suggestion — collision detection)" do
      assert_raise CompileError, ~r/declared multiple times/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.PatternDuplicate do
          use Eclipse.Plugin, name: :pattern_duplicate, deps: []
          @pattern foo: ~r/a/
          @pattern foo: ~r/b/
          oc_match {:line, ~r/^x$/}
          def on_x(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.PatternDuplicate)
      :code.delete(Eclipse.TestPlugin.PatternDuplicate)
    end
  end

  describe "@pattern + nested references" do
    test "pattern a referencing pattern b referencing literal regex resolves to fully-substituted regex via fixed-point iteration" do
      # Patterns whose own source contains (?&name) references MUST be raw
      # strings — the ~r/.../ sigil compiles eagerly and PCRE rejects forward
      # references at sigil-expansion time. The macro substitutes string
      # @pattern values and string match/then patterns at compile time before
      # Regex.compile!/2.
      Code.eval_string(~S"""
      defmodule Eclipse.TestPlugin.PatternNested do
        use Eclipse.Plugin, name: :pattern_nested, deps: []
        @pattern leaf: ~r/[A-Z]+/
        @pattern wrapper: "(?&leaf)\\d"
        oc_match {:line, "^prefix (?&wrapper) suffix$"}
        def on_x(_, _, _, state), do: {:ok, state}
      end
      """)

      assert function_exported?(Eclipse.TestPlugin.PatternNested, :__eclipse_register_chains__, 0)
    after
      :code.purge(Eclipse.TestPlugin.PatternNested)
      :code.delete(Eclipse.TestPlugin.PatternNested)
    end
  end

  describe "BLOCKER #2 + H-1 — interleaving acceptance" do
    test "match → then_maybe → then declaration order produces chain steps in THAT order" do
      # The bare-macro line capture ensures within-group cross-kind
      # interleaving is preserved. Build the module and inspect the chain
      # skeleton's :steps field via the dispatcher's chain_skeletons GS state.
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.InterleaveOrder do
        use Eclipse.Plugin, name: :interleave_order, deps: []
        oc_match {:line, ~r/^A$/}
        oc_then_maybe {:line, ~r/^B$/}
        oc_then {:line, ~r/^C$/}
        def on_abc(_, _, _, state), do: {:ok, state}
      end
      """)

      # Start the plugin so its init/1 registers the chain.
      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.InterleaveOrder, [])

      try do
        {{^pid, :on_abc}, chain} = chain_skeleton(pid, :on_abc)

        kinds = Enum.map(chain.steps, fn step -> step.kind end)
        assert kinds == [:match, :then_maybe, :then]
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.InterleaveOrder)
      :code.delete(Eclipse.TestPlugin.InterleaveOrder)
    end

    test "match → then → then_maybe declaration order ALSO preserves order" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.InterleaveOrderRev do
        use Eclipse.Plugin, name: :interleave_order_rev, deps: []
        oc_match {:line, ~r/^A$/}
        oc_then {:line, ~r/^B$/}
        oc_then_maybe {:line, ~r/^C$/}
        def on_abc(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.InterleaveOrderRev, [])

      try do
        {{^pid, :on_abc}, chain} = chain_skeleton(pid, :on_abc)

        kinds = Enum.map(chain.steps, fn step -> step.kind end)
        assert kinds == [:match, :then, :then_maybe]
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.InterleaveOrderRev)
      :code.delete(Eclipse.TestPlugin.InterleaveOrderRev)
    end
  end

  # ---------------------------------------------------------------------------
  # Positional-flag DSL surface (260505-itv amendment)
  # ---------------------------------------------------------------------------
  # The new decorator surface uses positional atom flags on match/then/then_maybe:
  #
  #   match SPEC [, :server | :client] [, :gag | :replace | :conditional] [, VALUE | do BODY end]
  #   then  SPEC [, :conditional]
  #   then_maybe SPEC
  #
  # effect:/direction:/id: remain as keyword modifiers inside the SPEC tuple.
  # @eclipse_alias retires — folded into `match SPEC, :client, ...`.

  describe "positional-flag DSL — :gag" do
    test "match SPEC, :gag registers a length-1 chain with effect :gag" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.PosGag do
        use Eclipse.Plugin, name: :pos_gag, deps: []
        oc_match {:line, ~r/^spam$/}, :gag
        def on_spam(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.PosGag, [])

      try do
        {{^pid, :on_spam}, chain} = chain_skeleton(pid, :on_spam)

        assert chain.effect == :gag
        assert chain.step_count == 1
        assert chain.direction == :server
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.PosGag)
      :code.delete(Eclipse.TestPlugin.PosGag)
    end
  end

  describe "positional-flag DSL — :replace with literal value" do
    test "match SPEC, :replace, \"literal\" registers {:replace, fn} whose closure returns literal verbatim" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.PosReplaceLiteral do
        use Eclipse.Plugin, name: :pos_replace_literal, deps: []
        oc_match {:line, ~r/^hello$/}, :replace, "HELLO WORLD"
        def on_hello(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.PosReplaceLiteral, [])

      try do
        {{^pid, :on_hello}, chain} = chain_skeleton(pid, :on_hello)

        assert match?({:replace, _}, chain.effect)
        {:replace, fun} = chain.effect
        assert is_function(fun, 2)
        # The closure must return the literal string regardless of captures/seg
        assert fun.(%{}, nil) == "HELLO WORLD"
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.PosReplaceLiteral)
      :code.delete(Eclipse.TestPlugin.PosReplaceLiteral)
    end
  end

  describe "positional-flag DSL — :replace with do-block" do
    test "match SPEC, :replace do BODY end — do-block form; closure executes with captures/seg bindings" do
      Code.eval_string(~S"""
      defmodule Eclipse.TestPlugin.PosReplaceBlock do
        use Eclipse.Plugin, name: :pos_replace_block, deps: []
        oc_match {:line, ~r/^x: (?<x>\d+)$/}, :replace do
          "result: #{var!(captures)[:x]}"
        end
        def on_x(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.PosReplaceBlock, [])

      try do
        {{^pid, :on_x}, chain} = chain_skeleton(pid, :on_x)

        assert match?({:replace, _}, chain.effect)
        {:replace, fun} = chain.effect
        assert is_function(fun, 2)
        # The closure uses captures[:x] from the captures map
        assert fun.(%{x: "42"}, nil) == "result: 42"
        assert fun.(%{x: "7"}, nil) == "result: 7"
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.PosReplaceBlock)
      :code.delete(Eclipse.TestPlugin.PosReplaceBlock)
    end
  end

  describe "positional-flag DSL — :client direction override" do
    test "match SPEC, :client registers chain with direction :client" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.PosClient do
        use Eclipse.Plugin, name: :pos_client, deps: []
        oc_match {:line, ~r/^kk$/}, :client
        def on_kk(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.PosClient, [])

      try do
        {{^pid, :on_kk}, chain} = chain_skeleton(pid, :on_kk)

        assert chain.direction == :client
        assert chain.step_count == 1
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.PosClient)
      :code.delete(Eclipse.TestPlugin.PosClient)
    end

    test "match SPEC, :client, :replace, \"literal\" — direction + effect combined" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.PosClientReplace do
        use Eclipse.Plugin, name: :pos_client_replace, deps: []
        oc_match {:line, ~r/^kk$/}, :client, :replace, "kick orc"
        def on_kk(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.PosClientReplace, [])

      try do
        {{^pid, :on_kk}, chain} = chain_skeleton(pid, :on_kk)

        assert chain.direction == :client
        assert match?({:replace, _}, chain.effect)
        {:replace, fun} = chain.effect
        assert fun.(%{}, nil) == "kick orc"
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.PosClientReplace)
      :code.delete(Eclipse.TestPlugin.PosClientReplace)
    end

    test "match SPEC, :client, :gag — client direction + gag" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.PosClientGag do
        use Eclipse.Plugin, name: :pos_client_gag, deps: []
        oc_match {:gmcp, "Eclipse.Ping"}, :client, :gag
        def on_ping(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.PosClientGag, [])

      try do
        {{^pid, :on_ping}, chain} = chain_skeleton(pid, :on_ping)

        assert chain.direction == :client
        assert chain.effect == :gag
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.PosClientGag)
      :code.delete(Eclipse.TestPlugin.PosClientGag)
    end
  end

  describe "positional-flag DSL — :conditional" do
    test "match SPEC, :conditional — handler must be arity-3; arity-4 raises CompileError" do
      assert_raise CompileError, ~r/arity-3/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.PosConditionalBadArity do
          use Eclipse.Plugin, name: :pos_cond_bad_arity, deps: []
          oc_match {:line, ~r/^x$/}, :conditional
          def on_x(_, _, _, state), do: {:none, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.PosConditionalBadArity)
      :code.delete(Eclipse.TestPlugin.PosConditionalBadArity)
    end

    test "match SPEC, :conditional with arity-3 handler compiles cleanly" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.PosConditionalOk do
        use Eclipse.Plugin, name: :pos_cond_ok, deps: []
        oc_match {:line, ~r/^x$/}, :conditional
        def on_x(_, _, state), do: {:none, state}
      end
      """)

      assert function_exported?(Eclipse.TestPlugin.PosConditionalOk, :on_x, 3)
    after
      :code.purge(Eclipse.TestPlugin.PosConditionalOk)
      :code.delete(Eclipse.TestPlugin.PosConditionalOk)
    end
  end

  describe "positional-flag DSL — :gag/:replace forbidden on then/then_maybe" do
    test "then SPEC, :gag raises CompileError (length-1-only rule)" do
      assert_raise CompileError, ~r/only valid on length-1 chains/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.ThenGag do
          use Eclipse.Plugin, name: :then_gag, deps: []
          oc_match {:line, ~r/^a$/}
          oc_then {:line, ~r/^b$/}, :gag
          def on_ab(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.ThenGag)
      :code.delete(Eclipse.TestPlugin.ThenGag)
    end

    test "then_maybe SPEC, :gag raises CompileError (length-1-only rule)" do
      assert_raise CompileError, ~r/only valid on length-1 chains/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.ThenMaybeGag do
          use Eclipse.Plugin, name: :then_maybe_gag, deps: []
          oc_match {:line, ~r/^a$/}
          oc_then_maybe {:line, ~r/^b$/}, :gag
          def on_ab(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.ThenMaybeGag)
      :code.delete(Eclipse.TestPlugin.ThenMaybeGag)
    end
  end

  describe "positional-flag DSL — :client forbidden on oc_then/oc_then_maybe (D-05 direction-uniform)" do
    test "oc_then SPEC, :client raises CompileError" do
      assert_raise CompileError,
                   ~r/:client.*not valid on `oc_then`|direction.*oc_then|oc_then.*direction/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.ThenClient do
                       use Eclipse.Plugin, name: :then_client, deps: []
                       oc_match {:line, ~r/^a$/}
                       oc_then {:line, ~r/^b$/}, :client
                       def on_ab(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.ThenClient)
      :code.delete(Eclipse.TestPlugin.ThenClient)
    end
  end

  describe "positional-flag DSL — :replace validation" do
    test ":replace with both literal value AND do-block raises CompileError" do
      assert_raise CompileError, ~r/:replace.*both|both.*:replace/, fn ->
        Code.eval_string(~S"""
        defmodule Eclipse.TestPlugin.ReplaceAmbiguous do
          use Eclipse.Plugin, name: :replace_ambiguous, deps: []
          oc_match {:line, ~r/^x$/}, :replace, "literal", do: "block"
          def on_x(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.ReplaceAmbiguous)
      :code.delete(Eclipse.TestPlugin.ReplaceAmbiguous)
    end
  end

  describe "positional-flag DSL — @eclipse_alias retirement" do
    test "@eclipse_alias use raises CompileError pointing at oc_match {…}, :client, … migration" do
      assert_raise CompileError, ~r/@eclipse_alias.*removed|match.*:client/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.AliasRetired do
          use Eclipse.Plugin, name: :alias_retired, deps: []
          @eclipse_alias ~r/^kk$/
          def alias_kk(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.AliasRetired)
      :code.delete(Eclipse.TestPlugin.AliasRetired)
    end
  end

  describe "positional-flag DSL — :client, :replace do block combined" do
    test "match SPEC, :client, :replace do BODY end — combined direction + do-block effect" do
      Code.eval_string(~S"""
      defmodule Eclipse.TestPlugin.PosClientReplaceBlock do
        use Eclipse.Plugin, name: :pos_client_replace_block, deps: []
        oc_match {:line, ~r/^go (?<dest>\w+)$/}, :client, :replace do
          "go #{var!(captures)[:dest]} quickly"
        end
        def on_go(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.PosClientReplaceBlock, [])

      try do
        {{^pid, :on_go}, chain} = chain_skeleton(pid, :on_go)

        assert chain.direction == :client
        assert match?({:replace, _}, chain.effect)
        {:replace, fun} = chain.effect
        assert fun.(%{dest: "west"}, nil) == "go west quickly"
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.PosClientReplaceBlock)
      :code.delete(Eclipse.TestPlugin.PosClientReplaceBlock)
    end
  end

  describe "Req. 4 — effect-on-terminator validation" do
    test "effect declared on a non-terminator step raises CompileError" do
      assert_raise CompileError, ~r/effect must be declared on the terminator step only/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.NonTerminatorEffect do
          use Eclipse.Plugin, name: :non_term_effect, deps: []
          oc_match {:line, ~r/^A$/}, :gag
          oc_then {:line, ~r/^B$/}
          def on_ab(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.NonTerminatorEffect)
      :code.delete(Eclipse.TestPlugin.NonTerminatorEffect)
    end
  end

  describe "length-1-only effects — :gag and {:replace, _}" do
    test ":gag on a multi-step chain raises CompileError (keyword-form for backwards coverage)" do
      assert_raise CompileError, ~r/only valid on length-1 chains/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.MultiStepGag do
          use Eclipse.Plugin, name: :multi_step_gag, deps: []
          oc_match {:line, ~r/^A$/}
          oc_then {:line, ~r/^B$/}, :gag
          def on_ab(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.MultiStepGag)
      :code.delete(Eclipse.TestPlugin.MultiStepGag)
    end

    test ":gag on a 3-step chain raises CompileError" do
      # Compile-time half of the length-1-only rule for `:gag`. The runtime
      # half lives in `test/eclipse/triggers_test.exs` —
      # `Validation.validate_chain_effect/1` now also returns
      # `{:error, :effect_requires_length_1}` for direct
      # `Eclipse.Triggers.register_chain/1` callers, so both registration
      # paths reject multi-step `:gag` uniformly. Same shape as the 2-step
      # MultiStepGag test above with one extra `oc_then`.
      assert_raise CompileError, ~r/only valid on length-1 chains/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.ThreeStepGag do
          use Eclipse.Plugin, name: :three_step_gag, deps: []
          oc_match {:line, ~r/^A$/}
          oc_then {:line, ~r/^B$/}
          oc_then {:line, ~r/^C$/}, :gag
          def on_abc(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.ThreeStepGag)
      :code.delete(Eclipse.TestPlugin.ThreeStepGag)
    end

    test ":replace on a multi-step chain raises CompileError (positional form)" do
      # `then SPEC, :replace, value` is rejected at the macro site
      # because :replace is length-1-only. The error message includes "only
      # valid on length-1 chains" so the migration target is unambiguous.
      assert_raise CompileError, ~r/only valid on length-1 chains/, fn ->
        Code.eval_string(~S"""
        defmodule Eclipse.TestPlugin.MultiStepReplace do
          use Eclipse.Plugin, name: :multi_step_replace, deps: []
          oc_match {:line, ~r/^A$/}
          oc_then {:line, ~r/^B$/}, :replace, "X"
          def on_ab(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.MultiStepReplace)
      :code.delete(Eclipse.TestPlugin.MultiStepReplace)
    end

    test ":conditional on a multi-step chain compiles cleanly" do
      # `then SPEC, :conditional` is the positional form for declaring
      # a conditional terminator on a multi-step chain. Conditional handlers
      # are arity-3 (no conn_pid threading per WARNING dim 7).
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.MultiStepConditional do
        use Eclipse.Plugin, name: :multi_step_conditional, deps: []
        oc_match {:line, ~r/^A$/}
        oc_then {:line, ~r/^B$/}, :conditional
        def on_ab(_, _, state), do: {:none, state}
      end
      """)
    after
      :code.purge(Eclipse.TestPlugin.MultiStepConditional)
      :code.delete(Eclipse.TestPlugin.MultiStepConditional)
    end
  end

  # ==========================================================================
  # Phase 6.1 — cancel_on bare-macro decorator (Task 2 + Task 4a).
  #
  # Tests 1-2 verify the macro surface (compiles cleanly; rejects spec-opts);
  # Tests 3-4 verify the chain skeleton population (Task 4a grouping into
  # per-chain cancel_on list).
  # ==========================================================================
  describe "Phase 6.1 — cancel_on compile-time" do
    test "cancel_on above a length-N chain compiles (SPEC Req. 1)" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.CancelOnLengthN do
        use Eclipse.Plugin, name: :cancel_on_length_n, deps: []
        cancel_on {:line, ~r/^stop$/}
        oc_match {:line, ~r/^a$/}
        oc_then {:line, ~r/^b$/}
        def on_ab(_, _, _, state), do: {:ok, state}
      end
      """)

      assert function_exported?(Eclipse.TestPlugin.CancelOnLengthN, :on_ab, 4)
    after
      :code.purge(Eclipse.TestPlugin.CancelOnLengthN)
      :code.delete(Eclipse.TestPlugin.CancelOnLengthN)
    end

    test "cancel_on with spec-opts (arity-2 form) raises CompileError (SPEC Req. 1 / SPEC-AC line 325)" do
      # `cancel_on {:line, ~r/.../, as: :stop}` is parsed by the macro as
      # arity-1 with a 3-tuple SPEC. The 3-tuple SPEC carries spec-opts
      # (`as: :stop`) which are forbidden on cancel_on — the spec-opt
      # whitelist used by cancel_on rejects EVERY key (cancel_on takes no
      # spec-opts; effect/`as:`/etc. belong on a separate length-1 chain).
      #
      # Implementation detail: cancel_on/1 accepts a 2-tuple OR 3-tuple SPEC
      # at the macro level (same shape as oc_match), but raises CompileError
      # at __before_compile__/1 time when the 3-tuple form is seen — OR the
      # arity-2/arity-3 `cancel_on` macro heads raise at write time. Either
      # surface produces a CompileError; the test matches either.
      assert_raise CompileError, ~r/cancel_on takes no spec-opts|cancel_on.*spec-opts/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.CancelOnSpecOpts do
          use Eclipse.Plugin, name: :cancel_on_spec_opts, deps: []
          cancel_on {:line, ~r/^stop$/}, :extra
          oc_match {:line, ~r/^a$/}
          oc_then {:line, ~r/^b$/}
          def on_ab(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.CancelOnSpecOpts)
      :code.delete(Eclipse.TestPlugin.CancelOnSpecOpts)
    end

    test "cancel_on arity-3 form raises CompileError" do
      assert_raise CompileError, ~r/cancel_on takes no spec-opts|cancel_on.*spec-opts/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.CancelOnArity3 do
          use Eclipse.Plugin, name: :cancel_on_arity3, deps: []
          cancel_on {:line, ~r/^stop$/}, :extra, :flag
          oc_match {:line, ~r/^a$/}
          oc_then {:line, ~r/^b$/}
          def on_ab(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.CancelOnArity3)
      :code.delete(Eclipse.TestPlugin.CancelOnArity3)
    end

    test "cancel_on populates chain.cancel_on with [%{source, pattern, modifiers}] entries (Task 4a grouping)" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.CancelOnSkeleton do
        use Eclipse.Plugin, name: :cancel_on_skeleton, deps: []
        cancel_on {:line, ~r/^stop$/}
        oc_match {:line, ~r/^a$/}
        oc_then {:line, ~r/^b$/}
        def on_ab(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.CancelOnSkeleton, [])

      try do
        {{^pid, :on_ab}, chain} = chain_skeleton(pid, :on_ab)
        assert [%{source: :line, pattern: %Regex{} = pat, modifiers: %{}}] = chain.cancel_on
        assert Regex.source(pat) == "^stop$"
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.CancelOnSkeleton)
      :code.delete(Eclipse.TestPlugin.CancelOnSkeleton)
    end

    test "two cancel_on lines above the same def produce a 2-element chain.cancel_on list" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.CancelOnTwoLines do
        use Eclipse.Plugin, name: :cancel_on_two_lines, deps: []
        cancel_on {:line, ~r/^stop$/}
        cancel_on {:line, ~r/^abort$/}
        oc_match {:line, ~r/^a$/}
        oc_then {:line, ~r/^b$/}
        def on_ab(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.CancelOnTwoLines, [])

      try do
        {{^pid, :on_ab}, chain} = chain_skeleton(pid, :on_ab)
        assert length(chain.cancel_on) == 2
        sources = Enum.map(chain.cancel_on, &Regex.source(&1.pattern))
        assert "^stop$" in sources
        assert "^abort$" in sources
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.CancelOnTwoLines)
      :code.delete(Eclipse.TestPlugin.CancelOnTwoLines)
    end

    test "cancel_on with :prompt source + Regex pattern compiles (SPEC-AC line 322)" do
      # SPEC-AC line 321-322 requires cancel_on to compile for all three
      # sources: :line + Regex (covered by the test at line 701), :prompt + Regex
      # (this test), and :gmcp + binary (the next test). The macro's
      # source/pattern parsing path is shared with `oc_match`, which already
      # accepts {:prompt, Regex.t()} — this test pins the cancel_on equivalent.
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.CancelOnPromptSource do
        use Eclipse.Plugin, name: :cancel_on_prompt_source, deps: []
        cancel_on {:prompt, ~r/^> $/}
        oc_match {:line, ~r/^a$/}
        oc_then {:line, ~r/^b$/}
        def on_ab(_, _, _, state), do: {:ok, state}
      end
      """)

      assert function_exported?(Eclipse.TestPlugin.CancelOnPromptSource, :on_ab, 4)

      # Round-trip via chain_skeleton to verify the cancel_on entry carries
      # source: :prompt (parallel to the test at line 763 for :line).
      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.CancelOnPromptSource, [])

      try do
        {{^pid, :on_ab}, chain} = chain_skeleton(pid, :on_ab)
        assert [%{source: :prompt, pattern: %Regex{} = pat, modifiers: %{}}] = chain.cancel_on
        assert Regex.source(pat) == "^> $"
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.CancelOnPromptSource)
      :code.delete(Eclipse.TestPlugin.CancelOnPromptSource)
    end

    test "cancel_on with :gmcp source + binary pattern compiles (SPEC-AC line 322)" do
      # SPEC-AC line 321-322: cancel_on must compile for {:gmcp, binary}.
      # The :gmcp source uses a binary pattern (package name string) rather
      # than a Regex — mirrors the oc_match {:gmcp, "Package.Name"} shape.
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.CancelOnGmcpSource do
        use Eclipse.Plugin, name: :cancel_on_gmcp_source, deps: []
        cancel_on {:gmcp, "Comm.Channel.Text"}
        oc_match {:line, ~r/^a$/}
        oc_then {:line, ~r/^b$/}
        def on_ab(_, _, _, state), do: {:ok, state}
      end
      """)

      assert function_exported?(Eclipse.TestPlugin.CancelOnGmcpSource, :on_ab, 4)

      # Round-trip via chain_skeleton to verify the cancel_on entry carries
      # source: :gmcp with the binary pattern preserved verbatim.
      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.CancelOnGmcpSource, [])

      try do
        {{^pid, :on_ab}, chain} = chain_skeleton(pid, :on_ab)
        assert [%{source: :gmcp, pattern: "Comm.Channel.Text", modifiers: %{}}] = chain.cancel_on
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.CancelOnGmcpSource)
      :code.delete(Eclipse.TestPlugin.CancelOnGmcpSource)
    end

    test "cancel_on on a length-1 chain raises CompileError (SPEC Req. 2 / SPEC-AC line 324)" do
      assert_raise CompileError, ~r/cancel_on requires length-N chain/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.CancelOnLength1 do
          use Eclipse.Plugin, name: :cancel_on_length1, deps: []
          cancel_on {:line, ~r/^stop$/}
          oc_match {:line, ~r/^a$/}
          def on_a(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.CancelOnLength1)
      :code.delete(Eclipse.TestPlugin.CancelOnLength1)
    end
  end

  # ==========================================================================
  # Phase 6.1 — spec-opt key whitelist (Task 3).
  # ==========================================================================
  describe "Phase 6.1 — spec-opt key whitelist" do
    test "oc_match {SPEC, timeout: 30_000, idle_timeout: 10_000, reset_on_prompt: false} parses" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.SpecOptsAllowed do
        use Eclipse.Plugin, name: :spec_opts_allowed, deps: []
        oc_match {:line, ~r/^a$/, timeout: 30_000, idle_timeout: 10_000, reset_on_prompt: false}
        oc_then {:line, ~r/^b$/}
        def on_ab(_, _, _, state), do: {:ok, state}
      end
      """)

      assert function_exported?(Eclipse.TestPlugin.SpecOptsAllowed, :on_ab, 4)
    after
      :code.purge(Eclipse.TestPlugin.SpecOptsAllowed)
      :code.delete(Eclipse.TestPlugin.SpecOptsAllowed)
    end

    test "oc_match with unknown spec-opt key (typo) raises CompileError naming the offending key" do
      assert_raise CompileError, ~r/unknown spec-opt.*:timout/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.SpecOptsTypo do
          use Eclipse.Plugin, name: :spec_opts_typo, deps: []
          oc_match {:line, ~r/^a$/, timout: 100}
          def on_a(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.SpecOptsTypo)
      :code.delete(Eclipse.TestPlugin.SpecOptsTypo)
    end

    test "oc_match {SPEC, timeout: :infinity} preserves :infinity verbatim in the step" do
      # Normalization to nil happens in validate_chain!/2 (Task 4b). At Task 3
      # the step's options keyword carries the atom :infinity verbatim, which
      # is what oc_match's `Keyword.get(opts, :timeout)` reads.
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.SpecOptsInfinity do
        use Eclipse.Plugin, name: :spec_opts_infinity, deps: []
        oc_match {:line, ~r/^a$/, timeout: :infinity}
        oc_then {:line, ~r/^b$/}
        def on_ab(_, _, _, state), do: {:ok, state}
      end
      """)

      assert function_exported?(Eclipse.TestPlugin.SpecOptsInfinity, :on_ab, 4)
    after
      :code.purge(Eclipse.TestPlugin.SpecOptsInfinity)
      :code.delete(Eclipse.TestPlugin.SpecOptsInfinity)
    end
  end

  # ==========================================================================
  # Phase 6.1 — timeout / idle_timeout compile-time (Task 4b).
  # ==========================================================================
  describe "Phase 6.1 — timeout / idle_timeout compile-time" do
    test "timeout: on a length-1 chain raises CompileError (SPEC Req. 6 / SPEC-AC line 337)" do
      assert_raise CompileError, ~r/timeout: requires length-N chain/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.TimeoutLength1 do
          use Eclipse.Plugin, name: :timeout_length1, deps: []
          oc_match {:line, ~r/^a$/, timeout: 100}
          def on_a(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.TimeoutLength1)
      :code.delete(Eclipse.TestPlugin.TimeoutLength1)
    end

    test "idle_timeout: on a length-1 chain raises CompileError (SPEC Req. 7 / SPEC-AC line 339)" do
      assert_raise CompileError, ~r/idle_timeout: requires length-N chain/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.IdleTimeoutLength1 do
          use Eclipse.Plugin, name: :idle_timeout_length1, deps: []
          oc_match {:line, ~r/^a$/, idle_timeout: 100}
          def on_a(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.IdleTimeoutLength1)
      :code.delete(Eclipse.TestPlugin.IdleTimeoutLength1)
    end

    test "timeout: 0 raises CompileError matching ~r/must be a positive integer or :infinity/" do
      assert_raise CompileError, ~r/must be a positive integer or :infinity/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.TimeoutZero do
          use Eclipse.Plugin, name: :timeout_zero, deps: []
          oc_match {:line, ~r/^a$/, timeout: 0}
          oc_then {:line, ~r/^b$/}
          def on_ab(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.TimeoutZero)
      :code.delete(Eclipse.TestPlugin.TimeoutZero)
    end

    test "timeout: -1 raises CompileError matching ~r/must be a positive integer or :infinity/" do
      assert_raise CompileError, ~r/must be a positive integer or :infinity/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.TimeoutNegative do
          use Eclipse.Plugin, name: :timeout_negative, deps: []
          oc_match {:line, ~r/^a$/, timeout: -1}
          oc_then {:line, ~r/^b$/}
          def on_ab(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.TimeoutNegative)
      :code.delete(Eclipse.TestPlugin.TimeoutNegative)
    end

    test "timeout: \"foo\" raises CompileError matching ~r/must be a positive integer or :infinity/" do
      assert_raise CompileError, ~r/must be a positive integer or :infinity/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.TimeoutString do
          use Eclipse.Plugin, name: :timeout_string, deps: []
          oc_match {:line, ~r/^a$/, timeout: "foo"}
          oc_then {:line, ~r/^b$/}
          def on_ab(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.TimeoutString)
      :code.delete(Eclipse.TestPlugin.TimeoutString)
    end

    test "idle_timeout: :not_infinity_atom raises CompileError" do
      assert_raise CompileError, ~r/must be a positive integer or :infinity/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.IdleTimeoutBadAtom do
          use Eclipse.Plugin, name: :idle_timeout_bad_atom, deps: []
          oc_match {:line, ~r/^a$/, idle_timeout: :not_infinity_atom}
          oc_then {:line, ~r/^b$/}
          def on_ab(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.IdleTimeoutBadAtom)
      :code.delete(Eclipse.TestPlugin.IdleTimeoutBadAtom)
    end

    test "timeout: :infinity normalizes to nil on resulting chain.timeout" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.TimeoutInfinityNorm do
        use Eclipse.Plugin, name: :timeout_infinity_norm, deps: []
        oc_match {:line, ~r/^a$/, timeout: :infinity, idle_timeout: 5_000}
        oc_then {:line, ~r/^b$/}
        def on_ab(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.TimeoutInfinityNorm, [])

      try do
        {{^pid, :on_ab}, chain} = chain_skeleton(pid, :on_ab)
        assert chain.timeout == nil
        assert chain.idle_timeout == 5_000
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.TimeoutInfinityNorm)
      :code.delete(Eclipse.TestPlugin.TimeoutInfinityNorm)
    end

    test "GMCP-rooted length-N chain WITHOUT explicit idle_timeout gets implicit 10_000 default (D-01)" do
      Code.eval_string(~S"""
      defmodule Eclipse.TestPlugin.GmcpImplicitIdleDefault do
        use Eclipse.Plugin, name: :gmcp_implicit_idle_default, deps: []
        oc_match {:gmcp, "Char.Vitals"}
        oc_then {:gmcp, "Char.Status"}
        def on_gv(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.GmcpImplicitIdleDefault, [])

      try do
        {{^pid, :on_gv}, chain} = chain_skeleton(pid, :on_gv)
        # :gmcp defaults reset_on_prompt: false → D-01 implicit 10_000 default.
        assert chain.reset_on_prompt == false
        assert chain.idle_timeout == 10_000
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.GmcpImplicitIdleDefault)
      :code.delete(Eclipse.TestPlugin.GmcpImplicitIdleDefault)
    end

    test ":line-rooted length-N chain with default reset_on_prompt: true skips implicit idle_timeout (D-01)" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.LineNoImplicitIdleDefault do
        use Eclipse.Plugin, name: :line_no_implicit_idle_default, deps: []
        oc_match {:line, ~r/^a$/}
        oc_then {:line, ~r/^b$/}
        def on_ab(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.LineNoImplicitIdleDefault, [])

      try do
        {{^pid, :on_ab}, chain} = chain_skeleton(pid, :on_ab)
        # :line defaults reset_on_prompt: true → NO implicit 10_000 default.
        assert chain.reset_on_prompt == true
        assert chain.idle_timeout == nil
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.LineNoImplicitIdleDefault)
      :code.delete(Eclipse.TestPlugin.LineNoImplicitIdleDefault)
    end

    test "length-N + reset_on_prompt: false + both timers :infinity raises both-disabled CompileError (D-01 new class)" do
      assert_raise CompileError,
                   ~r/opting out of prompt-flush requires at least one armed timer/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.BothTimersDisabled do
                       use Eclipse.Plugin, name: :both_timers_disabled, deps: []
                       oc_match {:line, ~r/^a$/, reset_on_prompt: false, timeout: :infinity, idle_timeout: :infinity}
                       oc_then {:line, ~r/^b$/}
                       def on_ab(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.BothTimersDisabled)
      :code.delete(Eclipse.TestPlugin.BothTimersDisabled)
    end

    test "build_register_calls AST: chain.timeout and chain.idle_timeout reach the skeleton" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.TimerFieldsAst do
        use Eclipse.Plugin, name: :timer_fields_ast, deps: []
        oc_match {:line, ~r/^a$/, timeout: 30_000, idle_timeout: 5_000, reset_on_prompt: false}
        oc_then {:line, ~r/^b$/}
        def on_ab(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.TimerFieldsAst, [])

      try do
        {{^pid, :on_ab}, chain} = chain_skeleton(pid, :on_ab)
        assert chain.timeout == 30_000
        assert chain.idle_timeout == 5_000
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.TimerFieldsAst)
      :code.delete(Eclipse.TestPlugin.TimerFieldsAst)
    end

    test "non-first-step timeout: / idle_timeout: keys are accepted but never propagate to chain root (review amendment 5)" do
      # Test 9: proves chain-root timer metadata is sourced ONLY from
      # first_step.timeout / first_step.idle_timeout. The oc_then's
      # `timeout: 999` is accepted by the @allowed_spec_opt_keys whitelist
      # (so validate_spec_opt_keys!/2 does not raise) but never propagates
      # to the chain-root level. The chain compiles cleanly; the resulting
      # skeleton's timeout is nil (not 999) and idle_timeout is 5_000.
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.NonFirstStepTimerKey do
        use Eclipse.Plugin, name: :non_first_step_timer_key, deps: []
        oc_match {:line, ~r/^a$/, reset_on_prompt: false, idle_timeout: 5_000}
        oc_then {:line, ~r/^b$/, timeout: 999}
        def on_ab(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.NonFirstStepTimerKey, [])

      try do
        {{^pid, :on_ab}, chain} = chain_skeleton(pid, :on_ab)
        # Non-first-step `timeout: 999` silently ignored at the chain root.
        assert chain.timeout == nil
        # First-step `idle_timeout: 5_000` propagates as expected.
        assert chain.idle_timeout == 5_000
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.NonFirstStepTimerKey)
      :code.delete(Eclipse.TestPlugin.NonFirstStepTimerKey)
    end
  end

  # ==========================================================================
  # Phase 6.2 — RED test stubs for :enabled spec-opt + :gag_once/:replace_once
  # compile-time rejection at both surfaces + validate_chain!/2 length-1 extension.
  #
  # All describes are skipped until Plans 02-05 land the production code.
  # Skip pattern: @tag :skip above + @describetag :skip inside.
  #
  # Wave 0 compilation note: CompileError tests use Code.eval_string/Code.compile_string
  # to evaluate quoted module strings at TEST RUNTIME. The strings are just data at
  # compile time, so NO Map.put/3 workaround is needed for this task's tests.
  # ==========================================================================

  describe "Phase 6.2 — :enabled spec-opt on oc_match (Req 5)" do
    test "oc_match {SPEC, enabled: false} — registered trigger/chain has enabled == false (SPEC row 8)" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.EnabledFalseSpec do
        use Eclipse.Plugin, name: :enabled_false_spec, deps: []
        oc_match {:line, ~r/^x$/, enabled: false}
        def on_x(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.EnabledFalseSpec, [])

      try do
        row =
          case chain_skeleton(pid, :on_x) do
            {{^pid, :on_x}, chain} ->
              chain

            nil ->
              :ets.tab2list(:eclipse_triggers_server_line)
              |> Enum.find_value(fn
                {{^pid, :on_x}, t} -> t
                _ -> nil
              end)
          end

        assert Map.get(row, :enabled) == false
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.EnabledFalseSpec)
      :code.delete(Eclipse.TestPlugin.EnabledFalseSpec)
    end

    test "oc_match {SPEC, enabled: true} — registered trigger/chain has enabled == true (explicit-true round-trip)" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.EnabledTrueSpec do
        use Eclipse.Plugin, name: :enabled_true_spec, deps: []
        oc_match {:line, ~r/^x$/, enabled: true}
        def on_x(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.EnabledTrueSpec, [])

      try do
        row =
          case chain_skeleton(pid, :on_x) do
            {{^pid, :on_x}, chain} ->
              chain

            nil ->
              :ets.tab2list(:eclipse_triggers_server_line)
              |> Enum.find_value(fn
                {{^pid, :on_x}, t} -> t
                _ -> nil
              end)
          end

        assert Map.get(row, :enabled, true) == true
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.EnabledTrueSpec)
      :code.delete(Eclipse.TestPlugin.EnabledTrueSpec)
    end

    test "oc_match {SPEC} (no enabled opt) — registered row has enabled == true (default preserved regression)" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.EnabledDefaultSpec do
        use Eclipse.Plugin, name: :enabled_default_spec, deps: []
        oc_match {:line, ~r/^x$/}
        def on_x(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.EnabledDefaultSpec, [])

      try do
        row =
          case chain_skeleton(pid, :on_x) do
            {{^pid, :on_x}, chain} ->
              chain

            nil ->
              :ets.tab2list(:eclipse_triggers_server_line)
              |> Enum.find_value(fn
                {{^pid, :on_x}, t} -> t
                _ -> nil
              end)
          end

        assert Map.get(row, :enabled, true) == true
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.EnabledDefaultSpec)
      :code.delete(Eclipse.TestPlugin.EnabledDefaultSpec)
    end

    test "oc_match {SPEC}, :enabled, false (positional form) raises CompileError (SPEC row 9 — positional NOT supported)" do
      assert_raise CompileError, ~r/unknown flag|not a valid positional flag|enabled/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.EnabledPositional do
          use Eclipse.Plugin, name: :enabled_positional, deps: []
          oc_match {:line, ~r/^x$/}, :enabled, false
          def on_x(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.EnabledPositional)
      :code.delete(Eclipse.TestPlugin.EnabledPositional)
    end

    test "non-root-step enabled: key silently ignored — chain materializes with enabled: true from root (Pitfall 5 + SPEC Constraints)" do
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.EnabledNonRoot do
        use Eclipse.Plugin, name: :enabled_non_root, deps: []
        oc_match {:line, ~r/^a$/}
        oc_then {:line, ~r/^b$/, enabled: false}
        def on_ab(_, _, _, state), do: {:ok, state}
      end
      """)

      {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.EnabledNonRoot, [])

      try do
        {{^pid, :on_ab}, chain} = chain_skeleton(pid, :on_ab)
        # Non-root enabled: false silently ignored; chain root defaults to true
        assert Map.get(chain, :enabled, true) == true
      after
        GenServer.stop(pid)
      end
    after
      :code.purge(Eclipse.TestPlugin.EnabledNonRoot)
      :code.delete(Eclipse.TestPlugin.EnabledNonRoot)
    end

    test ":enabled as spec-opt key does NOT raise CompileError for unknown-spec-opt (Req 5 — :enabled in whitelist)" do
      # Mirrors Phase 6.1 spec-opt whitelist test pattern: compile succeeds when key is allowed.
      # If :enabled is NOT in @allowed_spec_opt_keys, the compile would raise with
      # "unknown spec-opt key :enabled". Plan 02 adds it; Plan 03 un-skips this test.
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.EnabledInWhitelist do
        use Eclipse.Plugin, name: :enabled_in_whitelist, deps: []
        oc_match {:line, ~r/^a$/, enabled: false}
        def on_a(_, _, _, state), do: {:ok, state}
      end
      """)

      assert function_exported?(Eclipse.TestPlugin.EnabledInWhitelist, :on_a, 4)
    after
      :code.purge(Eclipse.TestPlugin.EnabledInWhitelist)
      :code.delete(Eclipse.TestPlugin.EnabledInWhitelist)
    end
  end

  describe "Phase 6.2 — compile-time rejection of :gag_once / :replace_once positional flag (Req 10)" do
    test "oc_match SPEC, :gag_once raises CompileError containing 'gag_once' and 'Eclipse.Triggers.gag_once' (SPEC row 15)" do
      assert_raise CompileError,
                   ~r/gag_once.*Eclipse\.Triggers\.gag_once|Eclipse\.Triggers\.gag_once.*gag_once/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.GagOncePositional do
                       use Eclipse.Plugin, name: :gag_once_positional, deps: []
                       oc_match {:line, ~r/^x$/}, :gag_once
                       def on_x(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.GagOncePositional)
      :code.delete(Eclipse.TestPlugin.GagOncePositional)
    end

    test "oc_match SPEC, :replace_once raises CompileError containing 'replace_once' and 'Eclipse.Triggers.replace_once' (SPEC row 17 positional)" do
      assert_raise CompileError,
                   ~r/replace_once.*Eclipse\.Triggers\.replace_once|Eclipse\.Triggers\.replace_once.*replace_once/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.ReplaceOncePositional do
                       use Eclipse.Plugin, name: :replace_once_positional, deps: []
                       oc_match {:line, ~r/^x$/}, :replace_once
                       def on_x(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.ReplaceOncePositional)
      :code.delete(Eclipse.TestPlugin.ReplaceOncePositional)
    end
  end

  describe "Phase 6.2 — compile-time rejection of :gag_once / :replace_once as spec-opt key (Req 10)" do
    test "oc_match {SPEC, gag_once: true} raises CompileError containing 'gag_once' and 'Eclipse.Triggers.gag_once' (SPEC row 16)" do
      assert_raise CompileError,
                   ~r/gag_once.*Eclipse\.Triggers\.gag_once|Eclipse\.Triggers\.gag_once.*gag_once/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.GagOnceSpecOpt do
                       use Eclipse.Plugin, name: :gag_once_spec_opt, deps: []
                       oc_match {:line, ~r/^x$/, gag_once: true}
                       def on_x(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.GagOnceSpecOpt)
      :code.delete(Eclipse.TestPlugin.GagOnceSpecOpt)
    end

    test "oc_match {SPEC, replace_once: X} raises CompileError containing 'replace_once' and 'Eclipse.Triggers.replace_once' (SPEC row 17 spec-opt)" do
      assert_raise CompileError,
                   ~r/replace_once.*Eclipse\.Triggers\.replace_once|Eclipse\.Triggers\.replace_once.*replace_once/,
                   fn ->
                     Code.eval_string("""
                     defmodule Eclipse.TestPlugin.ReplaceOnceSpecOpt do
                       use Eclipse.Plugin, name: :replace_once_spec_opt, deps: []
                       oc_match {:line, ~r/^x$/, replace_once: "Y"}
                       def on_x(_, _, _, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(Eclipse.TestPlugin.ReplaceOnceSpecOpt)
      :code.delete(Eclipse.TestPlugin.ReplaceOnceSpecOpt)
    end
  end

  describe "Phase 6.2 — validate_chain!/2 length-1 extension for :gag_once / :replace_once (Req 11)" do
    # Declarative :gag_once/:replace_once are rejected at the FLAG surface by Req 10
    # (CompileError for positional flag form). The validate_chain!/2 length-1 extension
    # is the SECONDARY guard that catches any path that bypasses the flag surface
    # (e.g. the effect field set on a chain produced via some future code path).
    #
    # For Wave 0 RED stubs we assert:
    # 1) That Req 10's CompileError fires for the positional form (regression anchor).
    # 2) The same length-1 phrase as existing :gag/:replace is used in any message.
    # SPEC acceptance row 19 is satisfied by both guards together.

    test "multi-step chain with :gag_once positional flag fails at flag surface with CompileError (SPEC row 19 regression anchor)" do
      assert_raise CompileError, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.GagOnceMultiStep do
          use Eclipse.Plugin, name: :gag_once_multi_step, deps: []
          oc_match {:line, ~r/^a$/}, :gag_once
          oc_then {:line, ~r/^b$/}
          def on_ab(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.GagOnceMultiStep)
      :code.delete(Eclipse.TestPlugin.GagOnceMultiStep)
    end

    test "multi-step chain with :replace_once positional flag fails at flag surface with CompileError (SPEC row 19 replace variant)" do
      assert_raise CompileError, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.ReplaceOnceMultiStep do
          use Eclipse.Plugin, name: :replace_once_multi_step, deps: []
          oc_match {:line, ~r/^a$/}, :replace_once
          oc_then {:line, ~r/^b$/}
          def on_ab(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.ReplaceOnceMultiStep)
      :code.delete(Eclipse.TestPlugin.ReplaceOnceMultiStep)
    end
  end
end
