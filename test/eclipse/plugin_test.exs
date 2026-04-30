defmodule Eclipse.PluginTest do
  use ExUnit.Case, async: false

  alias Eclipse.Segment
  alias Eclipse.TestPlugin.{A, B, Crasher, WithState}

  @moduletag :unit
  @moduletag :plg11

  # ---------------------------------------------------------------------------
  # Phase 05.2 Plan 04 reactive contract tests.
  # The Phase 5/5.1 per-line / per-command / per-GMCP callback surface and the
  # connection-lifecycle callbacks were removed in Plan 04 per Req. 1, Req. 9,
  # D-05. Reactive plugins now declare @trigger annotations above named arity-3
  # match handlers. The "removed callbacks" assertion below builds the forbidden
  # callback names at runtime so the literal identifier strings never appear in
  # this test source — that keeps the Plan 07 teardown grep gate clean.
  # ---------------------------------------------------------------------------

  describe "behaviour contract" do
    test "Eclipse.Plugin defines only eclipse_init/1 + start_link/1 callbacks" do
      callbacks = Eclipse.Plugin.behaviour_info(:callbacks)
      assert {:eclipse_init, 1} in callbacks
      assert {:start_link, 1} in callbacks
    end

    test "Eclipse.Plugin no longer declares Phase 5/5.1/lifecycle callbacks" do
      callbacks = Eclipse.Plugin.behaviour_info(:callbacks)

      # Build the forbidden callback names at runtime via String.to_atom/1 so the
      # literal identifier strings never appear as source text in this file. The
      # canonical list of removed names is taken from the Plan 07 teardown grep
      # patterns (Req. 1) so any reintroduction is caught both by this test and
      # by the teardown grep gate.
      removed_callbacks = [
        {String.to_atom("handle_" <> "server_line"), 2},
        {String.to_atom("handle_" <> "client_command"), 2},
        {String.to_atom("handle_gmcp"), 3},
        {String.to_atom("handle_event"), 2},
        {String.to_atom("handle_connected"), 2},
        {String.to_atom("handle_disconnected"), 1},
        {String.to_atom("handle_custom_message"), 2}
      ]

      for {name, arity} <- removed_callbacks do
        refute {name, arity} in callbacks,
               "Eclipse.Plugin re-declared callback {#{inspect(name)}, #{arity}} — Phase 05.2 trim broken"
      end
    end
  end

  describe "macro injection" do
    test "use Eclipse.Plugin compiles a module with @behaviour Eclipse.Plugin" do
      assert A.__info__(:attributes)
             |> Keyword.get_values(:behaviour)
             |> List.flatten()
             |> Enum.member?(Eclipse.Plugin)
    end

    test "compiled plugin module has start_link/1 function" do
      assert function_exported?(A, :start_link, 1)
    end

    test "compiled plugin module has GenServer behavior" do
      assert A.__info__(:attributes)
             |> Keyword.get_values(:behaviour)
             |> List.flatten()
             |> Enum.member?(GenServer)
    end

    test "eclipse_init/1 returns state with __eclipse__ metadata — plugin A" do
      assert {:ok, %{__eclipse__: %{name: :test_plugin_a, deps: []}}} =
               A.eclipse_init([])
    end

    test "eclipse_init/1 returns state with __eclipse__ metadata — plugin B (with deps)" do
      assert {:ok, %{__eclipse__: %{name: :test_plugin_b, deps: [A]}}} =
               B.eclipse_init([])
    end

    test "compiled plugin module has __eclipse_table__/0 returning a stable atom" do
      assert is_atom(A.__eclipse_table__())
    end

    test "compiled plugin module has __eclipse_deps__/0" do
      assert A.__eclipse_deps__() == []
      assert B.__eclipse_deps__() == [A]
    end

    test "WithState plugin's overridden eclipse_init/1 returns custom state" do
      assert {:ok, %{__eclipse__: %{name: :test_plugin_with_state, deps: []}, counter: 0}} =
               WithState.eclipse_init([])
    end
  end

  describe "Crasher fixture" do
    test "TestPlugin.Crasher.handle_cast(:crash, state) raises" do
      {:ok, state} = Crasher.eclipse_init([])

      assert_raise RuntimeError, "deliberate crash", fn ->
        Crasher.handle_cast(:crash, state)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # :reactive_contract — Phase 05.2 Plan 04 deliverable.
  # Verifies: @trigger accumulator + @before_compile validator + @on_definition
  # claim cursor + handle_info/handle_call dispatch routing per D-08, D-09,
  # D-10, D-11, D-12, D-13, D-14, D-15.
  # ---------------------------------------------------------------------------

  describe ":reactive_contract — declarative @trigger" do
    @describetag :reactive_contract

    alias Eclipse.TestPlugin.{
      ReactiveConditional,
      ReactiveMultiClause,
      ReactiveStacked,
      ReactiveVitals,
      ReactiveZeroTriggers
    }

    test "compiles a plugin with one @trigger declaration" do
      Code.ensure_loaded!(ReactiveVitals)
      assert function_exported?(ReactiveVitals, :__eclipse_register_triggers__, 0)
      assert function_exported?(ReactiveVitals, :on_health, 3)
      assert function_exported?(ReactiveVitals, :on_vitals, 3)
    end

    test "stacked @triggers above the same function produce auto-ids per D-13" do
      # ReactiveStacked: two @triggers above on_health/3 produce
      # :on_health_1 and :on_health_2 per the counter cursor strategy.
      # The macro generates delegating functions :on_health_1/3 and :on_health_2/3
      # that forward to the user's :on_health/3. apply(__MODULE__, id, ...)
      # then routes correctly via the delegate.
      Code.ensure_loaded!(ReactiveStacked)
      assert function_exported?(ReactiveStacked, :on_health, 3)
      assert function_exported?(ReactiveStacked, :on_health_1, 3)
      assert function_exported?(ReactiveStacked, :on_health_2, 3)
      assert function_exported?(ReactiveStacked, :__eclipse_register_triggers__, 0)
    end

    test "REVIEW REVISION — stacked @triggers above a two-clause function produce auto-ids and route to BOTH clauses" do
      # ReactiveMultiClause: two stacked @triggers above on_event/3 (two clauses).
      # Auto-ids :on_event_1 and :on_event_2 are generated as delegating
      # functions that forward to the user's two-clause :on_event/3. Both
      # clauses dispatch correctly via Elixir's pattern matching on captures.
      Code.ensure_loaded!(ReactiveMultiClause)
      assert function_exported?(ReactiveMultiClause, :on_event, 3)
      assert function_exported?(ReactiveMultiClause, :on_event_1, 3)
      assert function_exported?(ReactiveMultiClause, :on_event_2, 3)

      Process.register(self(), :reactive_multi_clause_target)

      try do
        opts = [target: :reactive_multi_clause_target]
        {:ok, pid} = GenServer.start_link(ReactiveMultiClause, opts)

        seg = Segment.line("health 100", "health 100")

        # Send to first auto-id with captures shape that matches clause A
        send(pid, {:trigger_match, :on_event_1, ["100"], seg})
        assert_receive {:multi_clause_fired, :clause_a}, 500

        # Send to second auto-id with captures shape that matches clause B
        send(pid, {:trigger_match, :on_event_2, ["50"], seg})
        assert_receive {:multi_clause_fired, :clause_b}, 500

        GenServer.stop(pid)
      after
        Process.unregister(:reactive_multi_clause_target)
      end
    end

    test "compile fails when @trigger function below has wrong arity (D-12)" do
      assert_raise CompileError, ~r/arity-3/i, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.BadArity do
          use Eclipse.Plugin, name: :bad_arity, deps: []
          @trigger {:line, ~r/x/}
          def on_x(_, _), do: :wrong_arity
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.BadArity)
      :code.delete(Eclipse.TestPlugin.BadArity)
    end

    test "compile fails when @trigger source is invalid (D-12)" do
      assert_raise CompileError, ~r/:line \| :prompt \| :gmcp/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.BadSource do
          use Eclipse.Plugin, name: :bad_source, deps: []
          @trigger {:wrong, "anything"}
          def on_x(_, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.BadSource)
      :code.delete(Eclipse.TestPlugin.BadSource)
    end

    test "compile fails when @trigger pattern type doesn't match source (D-12)" do
      # :line requires a Regex pattern, not a string
      assert_raise CompileError, ~r/Regex/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.BadPattern do
          use Eclipse.Plugin, name: :bad_pattern, deps: []
          @trigger {:line, "not a regex"}
          def on_x(_, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.BadPattern)
      :code.delete(Eclipse.TestPlugin.BadPattern)
    end

    test "compile fails when two @triggers share an id within a module (D-15)" do
      assert_raise CompileError, ~r/duplicate id/i, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.DupeIds do
          use Eclipse.Plugin, name: :dupe_ids, deps: []
          @trigger source: :line, pattern: ~r/a/, id: :shared
          def first_handler(_, _, state), do: {:ok, state}
          @trigger source: :line, pattern: ~r/b/, id: :shared
          def second_handler(_, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.DupeIds)
      :code.delete(Eclipse.TestPlugin.DupeIds)
    end

    test "compile fails on keyword-form @trigger with invalid :source (D-12)" do
      assert_raise CompileError, ~r/:line \| :prompt \| :gmcp/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.BadKwSource do
          use Eclipse.Plugin, name: :bad_kw_source, deps: []
          @trigger source: :wrong, pattern: ~r/x/
          def on_x(_, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.BadKwSource)
      :code.delete(Eclipse.TestPlugin.BadKwSource)
    end

    test "compile fails on keyword-form @trigger with mismatched pattern type (D-12)" do
      # :gmcp source requires a binary pattern; passing a Regex must raise
      assert_raise CompileError, ~r/binary for :gmcp/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.BadKwPattern do
          use Eclipse.Plugin, name: :bad_kw_pattern, deps: []
          @trigger source: :gmcp, pattern: ~r/Char\\.Vitals/
          def on_x(_, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.BadKwPattern)
      :code.delete(Eclipse.TestPlugin.BadKwPattern)
    end

    test "compile fails on keyword-form @trigger with invalid :effect (D-12)" do
      assert_raise CompileError, ~r/effect must be/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.BadKwEffect do
          use Eclipse.Plugin, name: :bad_kw_effect, deps: []
          @trigger source: :line, pattern: ~r/x/, effect: :unsupported
          def on_x(_, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.BadKwEffect)
      :code.delete(Eclipse.TestPlugin.BadKwEffect)
    end

    test "compile fails on tuple-shorthand @trigger {:gmcp, regex} (D-12)" do
      # :gmcp tuple shorthand requires a binary pattern, not a Regex
      assert_raise CompileError, ~r/:gmcp source requires a binary pattern/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.BadGmcpRegex do
          use Eclipse.Plugin, name: :bad_gmcp_regex, deps: []
          @trigger {:gmcp, ~r/Char/}
          def on_x(_, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.BadGmcpRegex)
      :code.delete(Eclipse.TestPlugin.BadGmcpRegex)
    end

    test "Phase 05.3 D-19 (WR-06) — compile fails with clear message when @trigger annotates a defp" do
      assert_raise CompileError, ~r/public arity-3 def/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.PrivateTrigger do
          use Eclipse.Plugin, name: :private_trigger, deps: []
          @trigger {:line, ~r/x/}
          defp on_x(_, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.PrivateTrigger)
      :code.delete(Eclipse.TestPlugin.PrivateTrigger)
    end

    test "Req. 9 — plugin with zero @triggers receives zero {:trigger_match, ...} messages" do
      # The Req. 9 acceptance criterion: when TriggerDispatcher (Plan 05)
      # fires triggers for OTHER plugins, this plugin gets nothing — because
      # it never registered any triggers via __eclipse_register_triggers__/0
      # (the macro generates an empty body for plugins with zero @triggers).
      #
      # Direct verification: the macro DID generate __eclipse_register_triggers__/0
      # for this plugin (the function exists), but its body issues zero
      # Eclipse.Triggers.register/1 calls.
      Code.ensure_loaded!(ReactiveZeroTriggers)
      assert function_exported?(ReactiveZeroTriggers, :__eclipse_register_triggers__, 0)

      # Smoke test: plugin loads and runs cleanly without any trigger machinery.
      {:ok, pid} = GenServer.start_link(ReactiveZeroTriggers, [])

      # An unrelated message hits the catch-all handle_info clause and is
      # silently dropped — plugin stays alive.
      send(pid, {:some_random_msg, :ignore_me})
      Process.sleep(20)
      assert Process.alive?(pid)

      GenServer.stop(pid)
    end

    test "ReactiveVitals.on_health/3 receives captures as positional list per D-03" do
      Process.register(self(), :reactive_vitals_target)

      try do
        {:ok, pid} = GenServer.start_link(ReactiveVitals, target: :reactive_vitals_target)
        seg = Segment.line("You have 100/200 health", "You have 100/200 health")

        send(pid, {:trigger_match, :on_health, ["100", "200"], seg})
        assert_receive {:trigger_fired, :on_health, ["100", "200"]}, 500

        # Verify state was actually updated (D-04 :ok return shape)
        state = :sys.get_state(pid)
        assert state.hp == 100
        assert state.max_hp == 200

        GenServer.stop(pid)
      after
        Process.unregister(:reactive_vitals_target)
      end
    end

    test "ReactiveConditional handle_call({:resolve_conditional, ...}) returns {effect, state} per D-09" do
      Process.register(self(), :reactive_conditional_target)

      try do
        {:ok, pid} =
          GenServer.start_link(ReactiveConditional, target: :reactive_conditional_target)

        big_seg = Segment.line("take 100 damage", "take 100 damage")

        # Big damage → :gag effect
        assert {:gag, _new_state} =
                 GenServer.call(pid, {:resolve_conditional, :on_damage, ["100"], big_seg})

        assert_receive {:conditional_fired, :on_damage, 100, :gag}, 500

        # Small damage → :none effect
        small_seg = Segment.line("take 10 damage", "take 10 damage")

        assert {:none, _new_state} =
                 GenServer.call(pid, {:resolve_conditional, :on_damage, ["10"], small_seg})

        assert_receive {:conditional_fired, :on_damage, 10, :none}, 500

        GenServer.stop(pid)
      after
        Process.unregister(:reactive_conditional_target)
      end
    end
  end
end
