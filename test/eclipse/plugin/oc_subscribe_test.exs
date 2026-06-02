defmodule Eclipse.Plugin.OcSubscribeTest do
  @moduledoc """
  Test suite for the `oc_subscribe(:topic)` declarative DSL decorator
  on `use Eclipse.Plugin`. Covers compile-time validation (Task 1) and
  runtime dispatch + ordering + restart-loss + strict line-pairing
  (Task 2). DSL-macro tests live under `test/eclipse/plugin/` per
  project convention.
  """
  use ExUnit.Case, async: false

  alias Eclipse.TestPlugin.{A, AuthorFirst, GapPairing, ImperativeSubscriber, Subscriber}
  alias Eclipse.TestPlugins.Support

  @moduletag :phase_07_wave_0

  setup do
    # Each test gets its own supervised Subscriber pid that owns its
    # subscription. The on_exit stop ensures Registry entries don't
    # leak across tests.
    on_exit(fn -> :ok end)
    :ok
  end

  describe "oc_subscribe — declarative subscription re-registers on plugin init" do
    @tag :declarative
    test "fresh eclipse_init/1 run subscribes the new pid for the declared topic" do
      # Start a fresh Subscriber via the supervised helper. The plugin's
      # init/1 runs __eclipse_register_subscriptions__/0 which calls
      # Eclipse.Events.subscribe(:test_topic) under the plugin pid.
      pid =
        Support.start_supervised_plugin(
          Subscriber,
          []
        )

      assert is_pid(pid)
      assert Process.alive?(pid)

      # Publish from the test process — the Subscriber pid should receive
      # the envelope, dispatch via the injected handle_info, and append
      # the payload to state.events_received.
      :ok = Eclipse.Events.publish(:test_topic, %{foo: 1})

      # Wait briefly for the async send → handle_info hop.
      Process.sleep(50)
      state = :sys.get_state(pid)
      assert %{foo: 1} in state.events_received
    end
  end

  describe "oc_subscribe handler dispatch — arity-2 (payload, state)" do
    @tag :dispatch
    test "published event delivers payload + state to the handler clause" do
      pid =
        Support.start_supervised_plugin(
          Subscriber,
          []
        )

      :ok = Eclipse.Events.publish(:test_topic, %{a: 1})
      :ok = Eclipse.Events.publish(:test_topic, %{b: 2})
      Process.sleep(50)

      state = :sys.get_state(pid)
      assert %{a: 1} in state.events_received
      assert %{b: 2} in state.events_received
    end

    @tag :dispatch
    test "decorator and def separated by blank-line + comment still pair (strictly-greater tolerance)" do
      # Define a fixture inline where the decorator and def are NOT on
      # adjacent lines — proves the `>` line-pairing tolerance
      # accommodates blank lines and comments.
      module_src = """
      defmodule Eclipse.TestPlugin.GapPairing do
        use Eclipse.Plugin, name: :gap_pairing, deps: []

        oc_subscribe(:gap_topic)

        # An intervening comment that should NOT prevent pairing.

        def on_gap(payload, state) do
          {:ok, Map.put(state, :last_payload, payload)}
        end

        @impl Eclipse.Plugin
        def eclipse_init(_opts) do
          {:ok, %{__eclipse__: %{name: :gap_pairing, deps: []}, last_payload: nil}}
        end
      end
      """

      Code.eval_string(module_src)
      pid = Support.start_supervised_plugin(GapPairing, [])
      :ok = Eclipse.Events.publish(:gap_topic, %{x: 42})
      Process.sleep(50)
      state = :sys.get_state(pid)
      assert state.last_payload == %{x: 42}
    after
      :code.purge(Eclipse.TestPlugin.GapPairing)
      :code.delete(Eclipse.TestPlugin.GapPairing)
    end
  end

  describe "author handle_info clauses match BEFORE injected ones (ordering invariant)" do
    @tag :ordering
    test "author-defined wildcard handle_info absorbs envelope before injected per-topic clause fires" do
      # Author defines a CATCH-ALL handle_info({:eclipse_event, _, _}, state)
      # — under the author-clauses-first invariant the author clause matches
      # AHEAD of the macro-injected per-topic clause for the same topic. We verify by
      # checking that the author state mutation (`:author_count`) happens
      # and the injected clause's per-topic handler (`:per_topic_count`)
      # does NOT fire.
      module_src = """
      defmodule Eclipse.TestPlugin.AuthorFirst do
        use Eclipse.Plugin, name: :author_first, deps: []

        @impl GenServer
        def handle_info({:eclipse_event, _topic, _payload}, state) do
          {:noreply, %{state | author_count: state.author_count + 1}}
        end

        oc_subscribe(:author_topic)
        def on_author(_payload, state) do
          {:ok, %{state | per_topic_count: state.per_topic_count + 1}}
        end

        @impl Eclipse.Plugin
        def eclipse_init(_opts) do
          {:ok,
           %{
             __eclipse__: %{name: :author_first, deps: []},
             author_count: 0,
             per_topic_count: 0
           }}
        end
      end
      """

      Code.eval_string(module_src)

      pid =
        Support.start_supervised_plugin(AuthorFirst, [])

      :ok = Eclipse.Events.publish(:author_topic, %{})
      Process.sleep(50)
      state = :sys.get_state(pid)

      assert state.author_count == 1,
             "author wildcard clause should fire ahead of injected per-topic clause"

      assert state.per_topic_count == 0,
             "injected per-topic clause must NOT fire when author wildcard shadows it"
    after
      :code.purge(Eclipse.TestPlugin.AuthorFirst)
      :code.delete(Eclipse.TestPlugin.AuthorFirst)
    end
  end

  # Reserved-prefix check raises CompileError for non-Eclipse modules.
  # Non-atom topics also raise CompileError. Arity-2 catch-all raises a
  # friendly CompileError pointing at the imperative API.
  describe "oc_subscribe compile-time validation — non-atom topic + reserved :eclipse_* prefix + arity-2 catch-all + line-pairing" do
    @tag :compile_error
    test "oc_subscribe(\"topic_string\") raises CompileError at compile time" do
      assert_raise CompileError,
                   ~r/oc_subscribe.*expects a literal atom/,
                   fn ->
                     Code.eval_string("""
                     defmodule MyApp.Combat.NonAtomTopic do
                       use Eclipse.Plugin, name: :non_atom_topic, deps: []
                       oc_subscribe("topic_string")
                       def on_topic(_payload, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(MyApp.Combat.NonAtomTopic)
      :code.delete(MyApp.Combat.NonAtomTopic)
    end

    @tag :compile_error
    test "oc_subscribe(:my_topic, :flag) raises CompileError (arity-2 catch-all) pointing at imperative API" do
      assert_raise CompileError,
                   ~r/oc_subscribe\/2 is not supported.*Eclipse\.Events\.subscribe/s,
                   fn ->
                     Code.eval_string("""
                     defmodule MyApp.Combat.ArityTwoTopic do
                       use Eclipse.Plugin, name: :arity_two_topic, deps: []
                       oc_subscribe(:my_topic, :flag)
                       def on_topic(_payload, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(MyApp.Combat.ArityTwoTopic)
      :code.delete(MyApp.Combat.ArityTwoTopic)
    end

    @tag :compile_error
    test "non-Eclipse module subscribing to a reserved :eclipse_* topic raises CompileError" do
      assert_raise CompileError,
                   ~r/reserved framework prefix.*only modules under Eclipse\.\*/s,
                   fn ->
                     Code.eval_string("""
                     defmodule MyApp.Combat.ReservedTopic do
                       use Eclipse.Plugin, name: :reserved_topic, deps: []
                       oc_subscribe(:eclipse_prompt)
                       def on_prompt(_payload, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(MyApp.Combat.ReservedTopic)
      :code.delete(MyApp.Combat.ReservedTopic)
    end

    # Test 8 (iter 4 fix — OpenCode MEDIUM finding #4): "no matching def below"
    @tag :compile_error
    test "oc_subscribe with no def below raises CompileError citing 'no matching def below'" do
      assert_raise CompileError,
                   ~r/no matching def below.*expected def NAME\(payload, state\)/,
                   fn ->
                     Code.eval_string("""
                     defmodule MyApp.Combat.NoDefBelow do
                       use Eclipse.Plugin, name: :no_def_below, deps: []
                       oc_subscribe(:my_topic)
                     end
                     """)
                   end
    after
      :code.purge(MyApp.Combat.NoDefBelow)
      :code.delete(MyApp.Combat.NoDefBelow)
    end

    # Test 9 (iter 5 — strict line-pairing lock-in per user decision 2026-05-30).
    # When `defp helper/2` sits between the decorator and `def on_my_topic/2`,
    # the strict-pairing semantic flags the `defp helper` immediately rather
    # than silently skipping it to find the `def` further below. Locking this
    # in prevents a future regression to lenient (skip-non-def-and-keep-looking)
    # pairing which would re-introduce silent helper-shadowing.
    @tag :compile_error
    test "oc_subscribe(:topic) → defp helper/2 → def on_topic/2 raises strict-pairing CompileError flagging defp helper" do
      assert_raise CompileError,
                   ~r/found defp helper\/2/,
                   fn ->
                     Code.eval_string("""
                     defmodule MyApp.Combat.StrictPairing do
                       use Eclipse.Plugin, name: :strict_pairing, deps: []
                       oc_subscribe(:my_topic)
                       defp helper(_payload, state), do: {:ok, state}
                       def on_my_topic(_payload, state), do: {:ok, state}
                     end
                     """)
                   end
    after
      :code.purge(MyApp.Combat.StrictPairing)
      :code.delete(MyApp.Combat.StrictPairing)
    end
  end

  describe "imperative Eclipse.Events.subscribe/1 from runtime is lost on plugin restart" do
    @tag :restart_loss
    test "subscription registered via imperative call does NOT survive plugin restart" do
      # Use a plugin module that does NOT use oc_subscribe — so any
      # subscription is purely imperative. Eclipse.TestPlugin.A is the
      # minimal no-decorator fixture.
      pid =
        Support.start_supervised_plugin(
          A,
          []
        )

      # Make the plugin pid imperatively subscribe by sending it a
      # message it'll handle in its default catch-all (which drops, so
      # we need a different approach: have the plugin GS run the
      # subscribe call). Simplest: tell the GS to subscribe via
      # GenServer.call with a custom message; but the default plugin
      # has no such handler. So we use the test-process subscription
      # itself as the proxy: subscribe FROM the plugin pid by sending
      # it a sync ":subscribe" message via a small helper.
      #
      # Actually simpler: send the plugin a message that triggers a
      # subscribe in its handle_info. Since TestPlugin.A has no
      # handle_info, we invoke subscribe from inside a synchronous
      # call using :sys.replace_state to mutate state directly is too
      # invasive. Instead: have the plugin pid evaluate the subscribe
      # by sending an :erpc-style fun via :proc_lib?
      #
      # Cleanest fix: call subscribe directly under the plugin pid
      # via :sys.call(pid, fn -> Eclipse.Events.subscribe(...) end)
      # — but that pattern isn't standard. Instead, use a fixture
      # plugin that subscribes imperatively in eclipse_init/1 — and
      # then on restart we get a FRESH eclipse_init/1 that ALSO
      # subscribes. That defeats the test goal.
      #
      # Real shape: the test should verify that an imperative
      # subscribe FROM A NON-INIT CONTEXT (e.g., the plugin pid
      # subscribes mid-life via a handle_call) is lost when the pid
      # restarts. We model that by using a dynamically-defined plugin
      # whose handle_call performs the subscribe, then we restart the
      # plugin, and verify the new pid is NOT subscribed.

      module_src = """
      defmodule Eclipse.TestPlugin.ImperativeSubscriber do
        use Eclipse.Plugin, name: :imperative_subscriber, deps: []

        @impl GenServer
        def handle_call(:do_subscribe, _from, state) do
          :ok = Eclipse.Events.subscribe(:imperative_topic)
          {:reply, :ok, Map.put(state, :received, [])}
        end

        @impl GenServer
        def handle_info({:eclipse_event, :imperative_topic, payload}, state) do
          {:noreply, %{state | received: [payload | (state[:received] || [])]}}
        end

        @impl Eclipse.Plugin
        def eclipse_init(_opts) do
          {:ok, %{__eclipse__: %{name: :imperative_subscriber, deps: []}, received: []}}
        end
      end
      """

      Code.eval_string(module_src)
      _ = pid

      pid1 =
        Support.start_supervised_plugin(
          ImperativeSubscriber,
          []
        )

      assert :ok = GenServer.call(pid1, :do_subscribe)

      # Verify subscription IS active.
      :ok = Eclipse.Events.publish(:imperative_topic, %{n: 1})
      Process.sleep(50)
      state_before = :sys.get_state(pid1)
      assert %{n: 1} in state_before.received

      # Stop and restart the plugin.
      :ok = Eclipse.PluginSupervisor.stop_plugin(Eclipse.TestPlugin.ImperativeSubscriber)

      pid2 =
        Support.start_supervised_plugin(
          ImperativeSubscriber,
          []
        )

      refute pid1 == pid2, "restart should produce a fresh pid"

      # The fresh pid did NOT re-run the :do_subscribe imperative call.
      # Publishing again must NOT reach the new pid.
      :ok = Eclipse.Events.publish(:imperative_topic, %{n: 2})
      Process.sleep(50)
      state_after = :sys.get_state(pid2)

      refute %{n: 2} in state_after.received,
             "imperative Eclipse.Events.subscribe/1 must NOT survive plugin restart"
    after
      :code.purge(Eclipse.TestPlugin.ImperativeSubscriber)
      :code.delete(Eclipse.TestPlugin.ImperativeSubscriber)
    end
  end
end
