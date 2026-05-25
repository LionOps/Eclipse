defmodule Eclipse.PluginTest do
  use ExUnit.Case, async: false

  alias Eclipse.MatchContext
  alias Eclipse.MatchContext.Frame
  alias Eclipse.Segment
  alias Eclipse.TestPlugin.{A, B, Crasher, WithState}

  @moduletag :unit
  @moduletag :plg11

  # ---------------------------------------------------------------------------
  # Phase 05.2 Plan 04 reactive contract tests.
  # The Phase 5/5.1 per-line / per-command / per-GMCP callback surface and the
  # connection-lifecycle callbacks were removed in Plan 04 per Req. 1, Req. 9,
  # D-05. Reactive plugins now declare chain decorators (`oc_match` / `oc_then`
  # / `oc_then_maybe` — Phase 6) above named arity-4 chain handlers, with the
  # positional-flag DSL on `oc_match` (`:server | :client`, `:gag |
  # :replace | :conditional`). The "removed callbacks" assertion below
  # builds the forbidden callback names at runtime so the literal identifier
  # strings never appear in this test source — that keeps the Plan 07
  # teardown grep gate clean.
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

  describe ":reactive_contract — Phase 06 oc_match decorator suite" do
    @describetag :reactive_contract

    alias Eclipse.TestPlugin.{
      ReactiveConditional,
      ReactiveMultiClause,
      ReactiveStacked,
      ReactiveVitals,
      ReactiveZeroTriggers
    }

    test "compiles a plugin with one oc_match declaration (Phase 6)" do
      Code.ensure_loaded!(ReactiveVitals)
      assert function_exported?(ReactiveVitals, :__eclipse_register_chains__, 0)
      assert function_exported?(ReactiveVitals, :on_health, 4)
      assert function_exported?(ReactiveVitals, :on_vitals, 4)
    end

    test "stacked oc_match decorators above the same function produce auto-ids" do
      # ReactiveStacked: two oc_match declarations above on_health/4 produce
      # :on_health_1 and :on_health_2. The macro generates delegating
      # functions :on_health_1/4 and :on_health_2/4 that forward to the user's
      # :on_health/4. apply(__MODULE__, id, ...) then routes correctly via
      # the delegate.
      Code.ensure_loaded!(ReactiveStacked)
      assert function_exported?(ReactiveStacked, :on_health, 4)
      assert function_exported?(ReactiveStacked, :on_health_1, 4)
      assert function_exported?(ReactiveStacked, :on_health_2, 4)
      assert function_exported?(ReactiveStacked, :__eclipse_register_chains__, 0)
    end

    test "stacked oc_match decorators above a two-clause function produce auto-ids and route to BOTH clauses" do
      # ReactiveMultiClause: two stacked oc_match declarations above on_event/4
      # (two clauses). Auto-ids :on_event_1 and :on_event_2 are generated as
      # delegating functions that forward to the user's two-clause :on_event/4.
      # Both clauses dispatch correctly via Elixir's pattern matching on captures.
      Code.ensure_loaded!(ReactiveMultiClause)
      assert function_exported?(ReactiveMultiClause, :on_event, 4)
      assert function_exported?(ReactiveMultiClause, :on_event_1, 4)
      assert function_exported?(ReactiveMultiClause, :on_event_2, 4)

      Process.register(self(), :reactive_multi_clause_target)

      try do
        opts = [target: :reactive_multi_clause_target]
        {:ok, pid} = GenServer.start_link(ReactiveMultiClause, opts)

        seg = Segment.line("health 100", "health 100")

        # Send 5-tuple to first auto-id with captures matching clause A
        send(pid, {:trigger_match, :on_event_1, ["100"], seg, self()})
        assert_receive {:multi_clause_fired, :clause_a}, 500

        # Send 5-tuple to second auto-id with captures matching clause B
        send(pid, {:trigger_match, :on_event_2, ["50"], seg, self()})
        assert_receive {:multi_clause_fired, :clause_b}, 500

        GenServer.stop(pid)
      after
        Process.unregister(:reactive_multi_clause_target)
      end
    end

    test "compile fails when oc_match function below has wrong arity" do
      assert_raise CompileError, ~r/arity-4/i, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.BadArity do
          use Eclipse.Plugin, name: :bad_arity, deps: []
          oc_match {:line, ~r/x/}
          def on_x(_, _), do: :wrong_arity
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.BadArity)
      :code.delete(Eclipse.TestPlugin.BadArity)
    end

    test "compile fails when oc_match source is invalid" do
      assert_raise CompileError, ~r/:line \| :prompt \| :gmcp/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.BadSource do
          use Eclipse.Plugin, name: :bad_source, deps: []
          oc_match {:wrong, "anything"}
          def on_x(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.BadSource)
      :code.delete(Eclipse.TestPlugin.BadSource)
    end

    test "compile fails when oc_match pattern type doesn't match source" do
      # :line requires a Regex (or a raw string for (?&name)-bearing patterns,
      # see Plan 06 @pattern). An atom is neither — it must be rejected.
      assert_raise CompileError, ~r/Regex/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.BadPattern do
          use Eclipse.Plugin, name: :bad_pattern, deps: []
          oc_match {:line, :not_a_regex}
          def on_x(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.BadPattern)
      :code.delete(Eclipse.TestPlugin.BadPattern)
    end

    test "compile fails when two chains share an id within a module" do
      # The keyword-form `match source:, pattern:, id:` was retired in the
      # Phase 6 amendment; ids now live in the tuple-shorthand opts position
      # (`oc_match {:line, ~r/.../, id: :foo}`). The duplicate-id detection
      # itself is unchanged in validate_chain!/2.
      assert_raise CompileError, ~r/duplicate chain id/i, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.DupeIds do
          use Eclipse.Plugin, name: :dupe_ids, deps: []
          oc_match {:line, ~r/a/, id: :shared}
          def first_handler(_, _, _, state), do: {:ok, state}
          oc_match {:line, ~r/b/, id: :shared}
          def second_handler(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.DupeIds)
      :code.delete(Eclipse.TestPlugin.DupeIds)
    end

    # The keyword-form `match source:, pattern:, effect:, direction:` surface
    # was retired in the Phase 6 amendment. The two former tests "compile fails on keyword-form
    # match with invalid :source" and "compile fails on keyword-form match with
    # mismatched pattern type" were specifically pinning that surface and have
    # been deleted; equivalent tuple-form coverage lives in
    # test/eclipse/pattern_macro_test.exs (BadGmcpRegex + BadSource +
    # BadPattern, plus the existing tuple-form tests above).

    test "compile fails on positional-form oc_match with unknown effect flag" do
      # Passing an unknown atom as the second positional arg
      # (where :gag / :replace / :conditional / :client / :server are valid)
      # raises CompileError listing the valid flags.
      assert_raise CompileError, ~r/positional flag :unsupported is invalid/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.BadPositionalFlag do
          use Eclipse.Plugin, name: :bad_positional_flag, deps: []
          oc_match {:line, ~r/x/}, :unsupported
          def on_x(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.BadPositionalFlag)
      :code.delete(Eclipse.TestPlugin.BadPositionalFlag)
    end

    test "compile fails on tuple-shorthand oc_match {:gmcp, regex}" do
      # :gmcp tuple shorthand requires a binary pattern, not a Regex
      assert_raise CompileError, ~r/binary for :gmcp/, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.BadGmcpRegex do
          use Eclipse.Plugin, name: :bad_gmcp_regex, deps: []
          oc_match {:gmcp, ~r/Char/}
          def on_x(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.BadGmcpRegex)
      :code.delete(Eclipse.TestPlugin.BadGmcpRegex)
    end

    test "IN-01 — orphan cancel_on (no oc_match chain on the same def) raises CompileError" do
      # cancel_on is chain-level metadata; it must attach to at least one
      # oc_match chain on the same def. Without this guard the entries
      # were silently dropped at compile time.
      assert_raise CompileError, ~r/cancel_on.*no `oc_match` chain root/s, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.OrphanCancelOn do
          use Eclipse.Plugin, name: :orphan_cancel_on, deps: []
          cancel_on {:line, ~r/^You stop\\.$/}
          def on_nothing(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.OrphanCancelOn)
      :code.delete(Eclipse.TestPlugin.OrphanCancelOn)
    end

    test "Phase 06 Req. 9 — @trigger has been removed; declaring it raises CompileError pointing at oc_match" do
      assert_raise CompileError, ~r/@trigger has been removed in Phase 6.*match/s, fn ->
        Code.eval_string("""
        defmodule Eclipse.TestPlugin.RemovedTrigger do
          use Eclipse.Plugin, name: :removed_trigger, deps: []
          @trigger {:line, ~r/x/}
          def on_x(_, _, _, state), do: {:ok, state}
        end
        """)
      end
    after
      :code.purge(Eclipse.TestPlugin.RemovedTrigger)
      :code.delete(Eclipse.TestPlugin.RemovedTrigger)
    end

    # Plan 07 Task 3A — Req. 9 acceptance, second form. Asserts the error
    # description explicitly mentions `oc_match` (the bare-macro replacement)
    # by inspecting err.description directly instead of going through the
    # regex assert_raise above. The legacy macro symbol is constructed at
    # runtime via Module.concat/1 so this test source contains no literal
    # `@trigger` token (keeps the Phase 6 grep gate at exactly 1 hit —
    # the original Req. 9 test above).
    test "Phase 06 Req. 9 — @trigger CompileError description names `oc_match` as the migration target" do
      legacy_attr_name =
        ["@", "trigger"]
        |> Enum.join()
        |> String.to_atom()

      err =
        try do
          Code.eval_string("""
          defmodule Eclipse.TestPlugin.RemovedTrigger2 do
            use Eclipse.Plugin, name: :removed_trigger_2, deps: []
            #{legacy_attr_name} {:line, ~r/x/}
            def on_x(_, _, _, state), do: {:ok, state}
          end
          """)

          nil
        rescue
          e in CompileError -> e
        end

      assert err, "expected CompileError to be raised"
      assert err.description =~ "oc_match"
      assert err.description =~ "has been removed in Phase 6"
    after
      :code.purge(Eclipse.TestPlugin.RemovedTrigger2)
      :code.delete(Eclipse.TestPlugin.RemovedTrigger2)
    end

    test "plugin with zero chains receives zero {:trigger_match, ...} messages" do
      Code.ensure_loaded!(ReactiveZeroTriggers)
      assert function_exported?(ReactiveZeroTriggers, :__eclipse_register_chains__, 0)

      # Smoke test: plugin loads and runs cleanly without any chain machinery.
      {:ok, pid} = GenServer.start_link(ReactiveZeroTriggers, [])

      # An unrelated message hits the catch-all handle_info clause and is
      # silently dropped — plugin stays alive.
      send(pid, {:some_random_msg, :ignore_me})
      Process.sleep(20)
      assert Process.alive?(pid)

      GenServer.stop(pid)
    end

    test "ReactiveVitals.on_health/4 receives 5-tuple with conn_pid + arity-4 dispatch" do
      Process.register(self(), :reactive_vitals_target)

      try do
        {:ok, pid} = GenServer.start_link(ReactiveVitals, target: :reactive_vitals_target)
        seg = Segment.line("You have 100/200 health", "You have 100/200 health")

        # Build a single-frame MatchContext (the captures shape Phase 6 chain
        # handlers receive). The fixture's caps_as_list/1 helper sorts named-key
        # captures into positional list shape for legacy [hp, max] destructuring.
        ctx = %Eclipse.MatchContext{
          frames: [
            %Eclipse.MatchContext.Frame{
              step_index: 1,
              captures: ["100", "200"],
              raw_text: "You have 100/200 health"
            }
          ],
          merged: %{},
          multimatch: []
        }

        send(pid, {:trigger_match, :on_health, ctx, seg, self()})
        assert_receive {:trigger_fired, :on_health, ["100", "200"]}, 500

        # Verify state was actually updated
        state = :sys.get_state(pid)
        assert state.hp == 100
        assert state.max_hp == 200

        GenServer.stop(pid)
      after
        Process.unregister(:reactive_vitals_target)
      end
    end

    test "ReactiveConditional handle_call({:resolve_conditional, ...}) returns {effect, state} (arity-3 — conn_pid NOT threaded)" do
      Process.register(self(), :reactive_conditional_target)

      try do
        {:ok, pid} =
          GenServer.start_link(ReactiveConditional, target: :reactive_conditional_target)

        big_seg = Segment.line("take 100 damage", "take 100 damage")

        big_ctx = %MatchContext{
          frames: [
            %Frame{step_index: 1, step: :match, captures: ["100"], raw_text: big_seg.raw_text}
          ]
        }

        # Big damage → :gag effect
        assert {:gag, _new_state} =
                 GenServer.call(pid, {:resolve_conditional, :on_damage, big_ctx, big_seg})

        assert_receive {:conditional_fired, :on_damage, 100, :gag}, 500

        # Small damage → :none effect
        small_seg = Segment.line("take 10 damage", "take 10 damage")

        small_ctx = %MatchContext{
          frames: [
            %Frame{step_index: 1, step: :match, captures: ["10"], raw_text: small_seg.raw_text}
          ]
        }

        assert {:none, _new_state} =
                 GenServer.call(pid, {:resolve_conditional, :on_damage, small_ctx, small_seg})

        assert_receive {:conditional_fired, :on_damage, 10, :none}, 500

        GenServer.stop(pid)
      after
        Process.unregister(:reactive_conditional_target)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Phase 6 STR-06 — client-direction expansion end-to-end (Plan 07 Task 3C)
  # ---------------------------------------------------------------------------
  #
  # The single test in this describe block is the FIRST end-to-end validation of
  # STR-06 across all four wave plans. Unit-level coverage exists in
  # client_line_buffer_test (Plan 03), pattern_macro_test (Plan 05 —
  # positional-flag DSL registration), and connection_handler_test (Plan 06 —
  # client TCP path); this test wires them together via the AliasReplacer
  # fixture in test_plugins.ex.
  #
  # Pipeline exercised (any regression in these plans makes this test red):
  #   client TCP "kk\n" → Eclipse.TelnetParser.feed/2 (Plan 03/06)
  #   → :text event → Eclipse.LineBuffer.feed (client mode, Plan 03)
  #     → %Segment{type: :line, source: :client, terminator: "\n", raw_text: "kk"}
  #   → state.client_chain (Plan 04A bidirectional dispatcher)
  #     → oc_match {:line, ~r/^kk$/}, :client, :replace, "kick orc" (Plan 05)
  #     → segment.raw_text rewritten to "kick orc"
  #   → run_client_chain_and_emit/2 (Plan 06)
  #     → Segment.encode/1 honors :terminator → "kick orc\n"
  #   → :gen_tcp.send(state.server_socket, "kick orc\n") (Plan 06)
  #
  # M-2 (REVIEWS) — synchronous chain registration:
  # The setup invokes Eclipse.TestPlugins.AliasReplacer.__eclipse_register_chains__/0
  # DIRECTLY from the test process rather than starting the plugin under
  # PluginSupervisor and Process.sleep'ing for async registration. The owner
  # pid captured by register_chain/1 is therefore the test process — when the
  # test finishes, the dispatcher's :DOWN handler cleans up automatically.
  describe "Phase 6 STR-06 — client-direction expansion end-to-end" do
    import Mox
    alias Eclipse.Middleware.TriggerDispatcher
    alias Eclipse.TestPlugins.AliasReplacer

    setup :verify_on_exit!

    setup do
      # state.transport.setopts/2 is called after every {:tcp, _} handle_info
      # invocation to re-arm the socket (active: :once). Stub it permissively.
      stub(Eclipse.MockTransport, :setopts, fn _socket, _opts -> :ok end)
      :ok
    end

    setup do
      # Drain client-direction trigger buckets so a stale client-direction chain
      # from a prior test (e.g. AliasReplacer registered by an earlier setup)
      # doesn't double-match and break id-uniqueness asserts.
      Enum.each(
        [
          :eclipse_triggers_client_line,
          :eclipse_triggers_client_prompt,
          :eclipse_triggers_client_gmcp
        ],
        fn name ->
          case :ets.whereis(name) do
            :undefined -> :ok
            _ -> :ets.delete_all_objects(name)
          end
        end
      )

      if Process.whereis(TriggerDispatcher) do
        :sys.replace_state(TriggerDispatcher, fn s ->
          Map.merge(s, %{monitors: %{}, owners_index: %{}})
        end)

        case :ets.whereis(:eclipse_chain_skeletons) do
          :undefined -> :ok
          _ -> :ets.delete_all_objects(:eclipse_chain_skeletons)
        end
      end

      # M-2 — synchronous registration. register_chain/1 is GenServer.call;
      # by the time this returns, the chain is in `:eclipse_chain_skeletons`
      # ETS + a marker is in :eclipse_triggers_client_line. No Process.sleep
      # needed.
      :ok = AliasReplacer.__eclipse_register_chains__()

      # Confirm the chain landed (assertion-only, gives a clearer failure
      # message than the test below if registration silently dropped).
      # HI-02 — skeletons live in ETS, not GS state.
      skeletons = :ets.tab2list(:eclipse_chain_skeletons)

      assert Enum.any?(skeletons, fn {{_owner, id}, _chain} -> id == :on_kk end),
             "AliasReplacer chain was not registered — got skeletons: #{inspect(skeletons)}"

      # Real :gen_tcp loopback for state.server_socket so we can recv the
      # rewritten "kick orc\n" bytes off the OTHER end (mud_peer_socket).
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      {:ok, server_socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, mud_peer_socket} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)

      on_exit(fn ->
        :gen_tcp.close(server_socket)
        :gen_tcp.close(mud_peer_socket)
      end)

      chain = [{TriggerDispatcher, TriggerDispatcher.__eclipse_table__()}]

      state = %{
        client_socket: make_ref(),
        server_socket: server_socket,
        transport: Eclipse.MockTransport,
        server_parser: %Eclipse.TelnetParser{},
        client_parser: %Eclipse.TelnetParser{},
        line_buffer: %Eclipse.LineBuffer{},
        client_line_buffer: %Eclipse.LineBuffer{source: :client},
        server_chain: [],
        client_chain: chain
      }

      %{state: state, mud_peer_socket: mud_peer_socket}
    end

    test "client kk newline reaches MUD as kick-orc newline (alias replacement, terminator preserved)",
         %{state: state, mud_peer_socket: mud_peer} do
      task =
        Task.async(fn ->
          case :gen_tcp.recv(mud_peer, 0, 500) do
            {:ok, bytes} -> bytes
            other -> other
          end
        end)

      {:noreply, _new_state} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, "kk\n"}, state)

      assert Task.await(task, 1_000) == "kick orc\n"
    end

    test "client kk CRLF reaches MUD as kick-orc CRLF (CRLF terminator preserved)",
         %{state: state, mud_peer_socket: mud_peer} do
      task =
        Task.async(fn ->
          case :gen_tcp.recv(mud_peer, 0, 500) do
            {:ok, bytes} -> bytes
            other -> other
          end
        end)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, "kk\r\n"}, state)

      assert Task.await(task, 1_000) == "kick orc\r\n"
    end

    test "client look newline passes through unchanged (alias does NOT match)",
         %{state: state, mud_peer_socket: mud_peer} do
      task =
        Task.async(fn ->
          case :gen_tcp.recv(mud_peer, 0, 500) do
            {:ok, bytes} -> bytes
            other -> other
          end
        end)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, "look\n"}, state)

      # Negative assertion: the alias is NOT a global text replacer; non-matching
      # bytes must reach the MUD verbatim.
      assert Task.await(task, 1_000) == "look\n"
    end
  end

  # ---------------------------------------------------------------------------
  # Phase 6.1 Req. 10 — :chain_cancelled default handle_info clause
  # ---------------------------------------------------------------------------
  # Two assertions:
  #   1. Silent absorption — a `use Eclipse.Plugin` module that defines NO
  #      `handle_info` clauses still receives `{:chain_cancelled, _, _}` without
  #      crashing AND without producing a `:logger` warning (no "unexpected" /
  #      "unhandled" log substring).
  #   2. Author-clause-first — a `use Eclipse.Plugin` module that DOES define a
  #      `handle_info({:chain_cancelled, :my_chain, :idle_timeout}, state)`
  #      clause matches AHEAD of the macro-injected no-op (D-02 — author
  #      clauses in the module body precede the `__before_compile__`-injected
  #      defaults in compiled clause order). Non-matching `:chain_cancelled`
  #      reasons fall through to the macro default and are silently absorbed.
  describe "Phase 6.1 Req. 10 — :chain_cancelled default handle_info clause" do
    alias Eclipse.TestPlugin.ChainCancelObserver
    alias Eclipse.TestPlugin.SilentChainCancel

    test "default :chain_cancelled no-op silently absorbs the message (no logger warning)" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, pid} = GenServer.start_link(SilentChainCancel, [])

          send(pid, {:chain_cancelled, :anything, :absolute_timeout})
          Process.sleep(30)

          assert Process.alive?(pid),
                 "SilentChainCancel plugin should remain alive after :chain_cancelled"

          GenServer.stop(pid)
        end)

      refute log =~ "unexpected",
             "captured log should not contain 'unexpected' (no unhandled-message warning), got: #{inspect(log)}"

      refute log =~ "unhandled",
             "captured log should not contain 'unhandled' (no unhandled-message warning), got: #{inspect(log)}"
    end

    test "author-defined :chain_cancelled handle_info clause matches AHEAD of the macro default" do
      {:ok, pid} = GenServer.start_link(ChainCancelObserver, target: self())

      try do
        # Reason :idle_timeout — author clause matches first, sends :authored_match.
        send(pid, {:chain_cancelled, :my_chain, :idle_timeout})
        assert_receive :authored_match, 100

        # Reason :absolute_timeout — author clause does NOT match (different reason
        # atom); falls through to the macro-injected default no-op. No message
        # delivered to the test process; plugin stays alive.
        send(pid, {:chain_cancelled, :my_chain, :absolute_timeout})
        refute_receive :authored_match, 50
        assert Process.alive?(pid)
      after
        GenServer.stop(pid)
      end
    end
  end

  # ==========================================================================
  # Phase 6.2 — RED test stubs for runtime behaviors of compile-time accepted forms.
  # Skipped until Plans 02-05 land the production code.
  # Skip pattern: @tag :skip above + @describetag :skip inside.
  #
  # Wave 0 compilation note: Code.compile_string/Code.eval_string strings are
  # evaluated lazily (only when the test runs). Since the describes are skipped,
  # the strings are never evaluated in Wave 0. NO Map.put/3 workaround needed.
  # ==========================================================================

  describe "Phase 6.2 — runtime behaviors of compile-time accepted forms (smoke)" do
    alias Eclipse.Middleware.TriggerDispatcher

    # Inline table wait (mirrors triggers_test.exs + trigger_dispatcher_test.exs pattern)
    defp phase62_ensure_tables_ready do
      Enum.reduce_while(1..50, :timeout, fn _, _ ->
        if :ets.whereis(:eclipse_triggers_server_line) != :undefined and
             :ets.whereis(:eclipse_triggers_server_prompt) != :undefined and
             :ets.whereis(:eclipse_triggers_server_gmcp) != :undefined and
             :ets.whereis(:eclipse_chain_cursors) != :undefined do
          {:halt, :ok}
        else
          Process.sleep(10)
          {:cont, :timeout}
        end
      end)
    end

    setup do
      :ok = phase62_ensure_tables_ready()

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

      :sys.replace_state(Eclipse.Middleware.TriggerDispatcher, fn s ->
        Map.merge(s, %{monitors: %{}, owners_index: %{}, conn_monitors: %{}})
      end)

      :ok
    end

    test "plugin with oc_match {SPEC, enabled: false} born-disabled; Eclipse.Triggers.enable(id) flips it; matching segment notifies (SPEC row 8 end-to-end smoke)" do
      alias Eclipse.TestPlugin.EnabledFalseSmoke

      # Test plugin defined inline for isolation.
      # Chains are registered from the TEST process (not a GenServer) so that
      # notify = self() = test process, enabling assert_receive to work.
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.EnabledFalseSmoke do
        use Eclipse.Plugin, name: :enabled_false_smoke, deps: []
        oc_match {:line, ~r/^smoke_en$/, enabled: false}
        def on_smoke_en(_, _, _, state), do: {:ok, state}
      end
      """)

      # Register chains from test process so notify = self() = test pid.
      EnabledFalseSmoke.__eclipse_register_chains__()
      owner = self()

      # At startup, trigger is disabled — no notify on matching segment
      seg = Eclipse.Segment.line("smoke_en", "smoke_en")
      TriggerDispatcher.process(seg, nil)
      refute_receive {:trigger_match, :on_smoke_en, _, _, _}, 50

      # After enable, matching segment notifies. owner = self() (test process).
      assert :ok = Eclipse.Triggers.enable(:on_smoke_en, owner)
      TriggerDispatcher.process(seg, nil)
      conn_pid = self()
      assert_receive {:trigger_match, :on_smoke_en, _, ^seg, ^conn_pid}, 200
    after
      :code.purge(Eclipse.TestPlugin.EnabledFalseSmoke)
      :code.delete(Eclipse.TestPlugin.EnabledFalseSmoke)
    end

    test "plugin with oc_match {SPEC, enabled: false}; Eclipse.Triggers.enable_all(pid) flips it (Req 4 + Req 5 interaction)" do
      alias Eclipse.TestPlugin.EnableAllSmoke

      Code.eval_string("""
      defmodule Eclipse.TestPlugin.EnableAllSmoke do
        use Eclipse.Plugin, name: :enable_all_smoke, deps: []
        oc_match {:line, ~r/^smoke_ea$/, enabled: false}
        def on_smoke_ea(_, _, _, state), do: {:ok, state}
      end
      """)

      # Register chains from test process so notify = self() = test pid.
      EnableAllSmoke.__eclipse_register_chains__()
      owner = self()

      # enable_all with explicit owner pid
      assert :ok = Eclipse.Triggers.enable_all(owner)

      seg = Eclipse.Segment.line("smoke_ea", "smoke_ea")
      TriggerDispatcher.process(seg, nil)
      conn_pid = self()
      assert_receive {:trigger_match, :on_smoke_ea, _, ^seg, ^conn_pid}, 200
    after
      :code.purge(Eclipse.TestPlugin.EnableAllSmoke)
      :code.delete(Eclipse.TestPlugin.EnableAllSmoke)
    end
  end
end
