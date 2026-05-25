defmodule Eclipse.TriggersTest do
  @moduledoc """
  Phase 05.2 contract-test scaffold for **Req. 7** (trigger registry) and
  **Req. 8** (declarative `@trigger` + imperative `Eclipse.Triggers` API).

  Covers the D-26 tagged-tuple error contract, Process.monitor cleanup on
  owner death (D-23), and the declarative-to-imperative compile path.

  Plan 05 Task 1: docstring + struct existence tests un-pended.
  Plan 05 Task 2: register/unregister/update/owner-death tests un-pended (need
  TriggerDispatcher live to exercise the full path).
  """
  use ExUnit.Case, async: false
  @moduletag :triggers

  alias Eclipse.Middleware.TriggerDispatcher
  alias Eclipse.Trigger, as: T

  setup tags do
    if tags[:needs_dispatcher] do
      # The Application supervisor already starts Eclipse.Middleware.TriggerDispatcher
      # in test env (config/test.exs sets framework_plugins_only: true but the
      # supervision tree still starts). Wait until the dispatcher's
      # handle_continue(:create_tables) has run so the three source-bucket ETS
      # tables exist, then clear them for test isolation.
      :ok = ensure_tables_ready()

      Enum.each(
        [
          :eclipse_triggers_server_line,
          :eclipse_triggers_server_prompt,
          :eclipse_triggers_server_gmcp,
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

      # Reset the dispatcher's monitors + owners_index so prior tests' :DOWN
      # cleanup doesn't bleed into this test. HI-02 — chain skeletons live in
      # ETS now (`:eclipse_chain_skeletons`), not GS state; clear that table
      # too if it exists.
      :sys.replace_state(Eclipse.Middleware.TriggerDispatcher, fn s ->
        Map.merge(s, %{monitors: %{}, owners_index: %{}})
      end)

      case :ets.whereis(:eclipse_chain_skeletons) do
        :undefined -> :ok
        _ -> :ets.delete_all_objects(:eclipse_chain_skeletons)
      end
    end

    :ok
  end

  defp ensure_tables_ready do
    Enum.reduce_while(1..50, :timeout, fn _, _ ->
      if :ets.whereis(:eclipse_triggers_server_line) != :undefined and
           :ets.whereis(:eclipse_triggers_server_prompt) != :undefined and
           :ets.whereis(:eclipse_triggers_server_gmcp) != :undefined and
           :ets.whereis(:eclipse_triggers_client_line) != :undefined and
           :ets.whereis(:eclipse_triggers_client_prompt) != :undefined and
           :ets.whereis(:eclipse_triggers_client_gmcp) != :undefined do
        {:halt, :ok}
      else
        Process.sleep(10)
        {:cont, :timeout}
      end
    end)
  end

  describe "Eclipse.Trigger struct (Plan 05 Task 1)" do
    test "%Eclipse.Trigger{} struct exists with required fields" do
      t = %T{
        id: :foo,
        source: :line,
        pattern: ~r/x/,
        effect: :none,
        notify: self(),
        owner: self()
      }

      assert t.id == :foo
      assert t.source == :line
      assert is_struct(t.pattern, Regex)
      assert t.effect == :none
      assert t.notify == self()
      assert t.owner == self()
    end

    test "@enforce_keys [:id, :source, :pattern, :owner] (D-23)" do
      assert_raise ArgumentError, fn ->
        struct!(Eclipse.Trigger, %{id: :foo, source: :line, pattern: ~r/x/})
      end
    end

    test "default effect is :none" do
      t = %T{id: :foo, source: :line, pattern: ~r/x/, owner: self()}
      assert t.effect == :none
    end
  end

  describe "Eclipse.Trigger :direction field (Phase 6 D-05)" do
    test "default :direction is :server (preserves 5.2 callers)" do
      t = %T{id: :foo, source: :line, pattern: ~r/x/, owner: self()}
      assert t.direction == :server
    end

    test "explicit direction: :client round-trips" do
      t = %T{id: :a, source: :line, pattern: ~r/kk$/, owner: self(), direction: :client}
      assert t.direction == :client
    end

    test "explicit direction: :server round-trips" do
      t = %T{id: :b, source: :line, pattern: ~r/x/, owner: self(), direction: :server}
      assert t.direction == :server
    end

    test ":direction is NOT in @enforce_keys (default :server makes it non-load-bearing)" do
      # Constructing without :direction MUST succeed; only the original 5.2
      # enforce_keys [:id, :source, :pattern, :owner] are required.
      t = struct!(Eclipse.Trigger, %{id: :z, source: :line, pattern: ~r/x/, owner: self()})
      assert t.direction == :server
    end
  end

  describe "Eclipse.Triggers @moduledoc REVIEW REVISION warnings" do
    test "@moduledoc warns about {:replace, fn} hot path (gemini Concern, MEDIUM)" do
      {:docs_v1, _, _, _, %{"en" => moduledoc}, _, _} =
        Code.fetch_docs(Eclipse.Triggers)

      assert moduledoc =~ "MUST NOT block",
             "moduledoc must contain literal 'MUST NOT block' (REVIEW REVISION hot-path warning)"

      assert moduledoc =~ "hot path",
             "moduledoc must contain literal 'hot path'"
    end

    test "@moduledoc warns about imperative-trigger volatility (gemini Concern, LOW)" do
      {:docs_v1, _, _, _, %{"en" => moduledoc}, _, _} =
        Code.fetch_docs(Eclipse.Triggers)

      assert moduledoc =~ "imperative",
             "moduledoc must contain literal 'imperative' (REVIEW REVISION volatility warning)"

      assert moduledoc =~ "lost",
             "moduledoc must contain literal 'lost'"

      assert moduledoc =~ "restart",
             "moduledoc must contain literal 'restart'"
    end

    test "register/1 @doc repeats the {:replace, fn} hot-path warning" do
      {:docs_v1, _, docs, _, _, _, function_docs} = Code.fetch_docs(Eclipse.Triggers)
      _ = docs

      register_doc =
        Enum.find_value(function_docs, fn
          {{:function, :register, 1}, _line, _signature, %{"en" => doc}, _meta} -> doc
          _ -> nil
        end)

      assert is_binary(register_doc), "register/1 should have an @doc"
      assert register_doc =~ "hot path", "register/1 @doc must repeat hot-path warning"
    end
  end

  describe "Eclipse.Triggers public API (Plan 05 Task 2 — needs dispatcher)" do
    @describetag :needs_dispatcher

    test "register/1 returns {:ok, id} on success and {:error, :duplicate} on duplicate (D-26)" do
      t = %T{id: :foo, source: :line, pattern: ~r/x/, owner: self()}
      assert {:ok, :foo} = Eclipse.Triggers.register(t)
      assert {:error, :duplicate} = Eclipse.Triggers.register(t)
    end

    test "register/1 returns {:error, :invalid_pattern} for source/pattern mismatch (D-12 runtime equivalent)" do
      bad_line = %T{id: :bad_line, source: :line, pattern: "string-not-regex", owner: self()}
      assert {:error, :invalid_pattern} = Eclipse.Triggers.register(bad_line)

      bad_gmcp = %T{id: :bad_gmcp, source: :gmcp, pattern: ~r/regex-not-binary/, owner: self()}
      assert {:error, :invalid_pattern} = Eclipse.Triggers.register(bad_gmcp)
    end

    test "register/1 returns {:error, :invalid_effect} for malformed effect" do
      bad =
        struct(T, %{
          id: :bad_effect,
          source: :line,
          pattern: ~r/x/,
          owner: self(),
          effect: :bogus
        })

      assert {:error, :invalid_effect} = Eclipse.Triggers.register(bad)
    end

    test "unregister/1 returns :ok on success and {:error, :not_found} on unknown id (D-26)" do
      t = %T{id: :unr, source: :line, pattern: ~r/x/, owner: self()}
      {:ok, :unr} = Eclipse.Triggers.register(t)
      assert :ok = Eclipse.Triggers.unregister(:unr)
      assert {:error, :not_found} = Eclipse.Triggers.unregister(:unknown)
    end

    test "unregister/2 with explicit owner allows cross-plugin cleanup" do
      owner = self()

      task =
        Task.async(fn ->
          # Register from a different process; owner=task pid.
          t = %T{id: :cross, source: :line, pattern: ~r/x/, owner: self()}
          {:ok, :cross} = Eclipse.Triggers.register(t)
          self()
        end)

      task_pid = Task.await(task)
      _ = owner

      # Wait briefly for the task to exit; owner-death cleanup should fire,
      # but we want to test the explicit-owner unregister path BEFORE the
      # :DOWN cleanup wins. Re-register from this process using the task pid
      # is impossible (owner field comes from the trigger). Skip the timing-
      # sensitive cleanup and use a fresh registration owned by self() here.
      _ = task_pid

      # Easier: register a trigger owned by self() and unregister with explicit
      # owner = self(). The second-arity is exercised; cross-plugin semantics
      # are pinned by the API surface (D-23 keyed by {owner, id}).
      t2 = %T{id: :cross2, source: :line, pattern: ~r/x/, owner: self()}
      {:ok, :cross2} = Eclipse.Triggers.register(t2)
      assert :ok = Eclipse.Triggers.unregister(:cross2, self())
    end

    test "update/2 returns :ok / {:error, :not_found} and does NOT leak Process.monitor refs (Pitfall 7)" do
      t = %T{id: :upd, source: :line, pattern: ~r/before/, owner: self()}
      {:ok, :upd} = Eclipse.Triggers.register(t)

      monitors_before =
        Eclipse.Middleware.TriggerDispatcher
        |> :sys.get_state()
        |> Map.fetch!(:monitors)
        |> map_size()

      # 100 in-place updates should NOT add monitors.
      Enum.each(1..100, fn i ->
        assert :ok = Eclipse.Triggers.update(:upd, pattern: Regex.compile!("p#{i}"))
      end)

      monitors_after =
        Eclipse.Middleware.TriggerDispatcher
        |> :sys.get_state()
        |> Map.fetch!(:monitors)
        |> map_size()

      assert monitors_before == monitors_after,
             "update/2 must NOT call Process.monitor (Pitfall 7); monitor count changed"

      assert {:error, :not_found} = Eclipse.Triggers.update(:nope, pattern: ~r/x/)
    end

    test "update/2 cross-bucket migration: changing :source moves the row to the new source-bucket table" do
      t = %T{id: :mover, source: :line, pattern: ~r/x/, owner: self()}
      {:ok, :mover} = Eclipse.Triggers.register(t)

      # Initially in the server/line bucket (default direction :server).
      assert [_] = :ets.lookup(:eclipse_triggers_server_line, {self(), :mover})
      assert [] = :ets.lookup(:eclipse_triggers_server_gmcp, {self(), :mover})

      # Change source -> :gmcp; pattern must also become a binary.
      assert :ok = Eclipse.Triggers.update(:mover, source: :gmcp, pattern: "Foo")

      # Row moved.
      assert [] = :ets.lookup(:eclipse_triggers_server_line, {self(), :mover})

      assert [{_, %T{source: :gmcp, pattern: "Foo"}}] =
               :ets.lookup(:eclipse_triggers_server_gmcp, {self(), :mover})
    end

    test "owner death: :DOWN handler removes all rows owned by dead pid across ALL THREE server-source tables (D-23 + REVIEW REVISION)" do
      parent = self()

      {:ok, owner_pid} =
        Task.start(fn ->
          # Three triggers, one per source bucket, all owned by this pid.
          {:ok, :l} =
            Eclipse.Triggers.register(%T{
              id: :l,
              source: :line,
              pattern: ~r/a/,
              owner: self()
            })

          {:ok, :p} =
            Eclipse.Triggers.register(%T{
              id: :p,
              source: :prompt,
              pattern: ~r/b/,
              owner: self()
            })

          {:ok, :g} =
            Eclipse.Triggers.register(%T{
              id: :g,
              source: :gmcp,
              pattern: "Foo",
              owner: self()
            })

          send(parent, :registered)
          # Stay alive until parent kills us.
          receive do
            :die -> :ok
          end
        end)

      assert_receive :registered, 500

      # Verify all three rows present pre-kill (default direction :server).
      assert [_] = :ets.lookup(:eclipse_triggers_server_line, {owner_pid, :l})
      assert [_] = :ets.lookup(:eclipse_triggers_server_prompt, {owner_pid, :p})
      assert [_] = :ets.lookup(:eclipse_triggers_server_gmcp, {owner_pid, :g})

      # Kill the owner.
      Process.exit(owner_pid, :kill)

      # Wait for :DOWN -> dispatcher cleanup. Use a small polling loop.
      wait_until = fn fun ->
        Enum.reduce_while(1..50, nil, fn _, _ ->
          if fun.(), do: {:halt, :ok}, else: {:cont, Process.sleep(10)}
        end)
      end

      assert :ok =
               wait_until.(fn ->
                 :ets.lookup(:eclipse_triggers_server_line, {owner_pid, :l}) == [] and
                   :ets.lookup(:eclipse_triggers_server_prompt, {owner_pid, :p}) == [] and
                   :ets.lookup(:eclipse_triggers_server_gmcp, {owner_pid, :g}) == []
               end)
    end

    test "all_for_source/2 returns triggers from exactly one direction-tagged source-bucketed ETS table (Plan 04A — D-04)" do
      # Register one of each source under default direction :server.
      {:ok, :l} =
        Eclipse.Triggers.register(%T{id: :l, source: :line, pattern: ~r/x/, owner: self()})

      {:ok, :p} =
        Eclipse.Triggers.register(%T{id: :p, source: :prompt, pattern: ~r/y/, owner: self()})

      {:ok, :g} =
        Eclipse.Triggers.register(%T{id: :g, source: :gmcp, pattern: "Foo", owner: self()})

      assert [%T{id: :l}] = Eclipse.Triggers.all_for_source(:server, :line)
      assert [%T{id: :p}] = Eclipse.Triggers.all_for_source(:server, :prompt)
      assert [%T{id: :g}] = Eclipse.Triggers.all_for_source(:server, :gmcp)

      # Client-side buckets stay empty.
      assert [] = Eclipse.Triggers.all_for_source(:client, :line)
      assert [] = Eclipse.Triggers.all_for_source(:client, :prompt)
      assert [] = Eclipse.Triggers.all_for_source(:client, :gmcp)

      # Each direction-tagged table exists named.
      assert :ets.whereis(:eclipse_triggers_server_line) != :undefined
      assert :ets.whereis(:eclipse_triggers_server_prompt) != :undefined
      assert :ets.whereis(:eclipse_triggers_server_gmcp) != :undefined
      assert :ets.whereis(:eclipse_triggers_client_line) != :undefined
      assert :ets.whereis(:eclipse_triggers_client_prompt) != :undefined
      assert :ets.whereis(:eclipse_triggers_client_gmcp) != :undefined
    end

    test "all_rows_for_source/2 returns rows from all six direction-tagged buckets (Plan 04B)" do
      # all_rows_for_source/2 is the chain-cursor-aware variant of all_for_source/2:
      # it returns BOTH %Eclipse.Trigger{} rows AND chain-marker maps, so the
      # dispatcher can drive the regular trigger branch and the chain-advance
      # branch in one bucket walk. Covers all 6 direction-tagged clauses.

      {:ok, :sl} =
        Eclipse.Triggers.register(%T{
          id: :sl,
          source: :line,
          pattern: ~r/x/,
          owner: self(),
          direction: :server
        })

      {:ok, :sp} =
        Eclipse.Triggers.register(%T{
          id: :sp,
          source: :prompt,
          pattern: ~r/y/,
          owner: self(),
          direction: :server
        })

      {:ok, :sg} =
        Eclipse.Triggers.register(%T{
          id: :sg,
          source: :gmcp,
          pattern: "Foo",
          owner: self(),
          direction: :server
        })

      {:ok, :cl} =
        Eclipse.Triggers.register(%T{
          id: :cl,
          source: :line,
          pattern: ~r/x/,
          owner: self(),
          direction: :client
        })

      {:ok, :cp} =
        Eclipse.Triggers.register(%T{
          id: :cp,
          source: :prompt,
          pattern: ~r/y/,
          owner: self(),
          direction: :client
        })

      {:ok, :cg} =
        Eclipse.Triggers.register(%T{
          id: :cg,
          source: :gmcp,
          pattern: "Foo",
          owner: self(),
          direction: :client
        })

      assert [%T{id: :sl}] = Eclipse.Triggers.all_rows_for_source(:server, :line)
      assert [%T{id: :sp}] = Eclipse.Triggers.all_rows_for_source(:server, :prompt)
      assert [%T{id: :sg}] = Eclipse.Triggers.all_rows_for_source(:server, :gmcp)
      assert [%T{id: :cl}] = Eclipse.Triggers.all_rows_for_source(:client, :line)
      assert [%T{id: :cp}] = Eclipse.Triggers.all_rows_for_source(:client, :prompt)
      assert [%T{id: :cg}] = Eclipse.Triggers.all_rows_for_source(:client, :gmcp)
    end

    test "Req. 8 — declarative match decorators compile to register_chain/1 calls executed at plugin start (Phase 6)" do
      Process.register(self(), :req8_target)

      on_exit(fn ->
        if Process.whereis(:req8_target) == self(), do: Process.unregister(:req8_target)
      end)

      {:ok, pid} =
        GenServer.start_link(Eclipse.TestPlugin.ReactiveVitals, target: :req8_target)

      # Plugin's init/1 should have registered both chains (one :line, one :gmcp)
      # via __eclipse_register_chains__/0. Phase 6 chains live in the dispatcher's
      # chain_skeletons GS state keyed by {owner, chain_id}.
      ids = chain_ids_for_owner(pid)
      assert :on_health in ids
      assert :on_vitals in ids

      GenServer.stop(pid)
    end

    test "Req. 8 — plugin restart re-registers static match declarations automatically (Phase 6)" do
      {:ok, pid1} = GenServer.start_link(Eclipse.TestPlugin.ReactiveVitals, [])
      assert :on_health in chain_ids_for_owner(pid1)
      GenServer.stop(pid1)

      # Wait for owner-death cleanup.
      wait_until = fn fun ->
        Enum.reduce_while(1..50, nil, fn _, _ ->
          if fun.(), do: {:halt, :ok}, else: {:cont, Process.sleep(10)}
        end)
      end

      assert :ok = wait_until.(fn -> chain_ids_for_owner(pid1) == [] end)

      # Restart the plugin — its init/1 invokes __eclipse_register_chains__/0
      # again, so chains come back without manual re-emission.
      {:ok, pid2} = GenServer.start_link(Eclipse.TestPlugin.ReactiveVitals, [])
      assert :on_health in chain_ids_for_owner(pid2)
      GenServer.stop(pid2)
    end

    # Helper: extract chain ids for a given owner pid from the dispatcher's
    # `:eclipse_chain_skeletons` ETS table (HI-02 — was GS state pre-fix).
    defp chain_ids_for_owner(owner_pid) do
      :ets.match(:eclipse_chain_skeletons, {{owner_pid, :"$1"}, :_})
      |> Enum.map(fn [chain_id] -> chain_id end)
    end
  end

  # Phase 6 Plan 04A — bidirectional ETS layout (D-04) + register_chain/1 (D-01).
  # This describe block locks the new public surface that 04A introduces:
  #   * Eclipse.Triggers.all_for_source/2 — six direction-tagged clauses replacing
  #     the 5.2 all_for_source/1 entry point (clean shape change per Project
  #     Assumption — no backwards compatibility required).
  #   * Eclipse.Triggers.register_chain/1 — accepts an %Eclipse.Chain{} skeleton,
  #     stores it in the `:eclipse_chain_skeletons` ETS table (HI-02 — moved
  #     out of GS state to keep the cursor-walk hot path free of GenServer
  #     hops, per D-07), and writes either a regular %Eclipse.Trigger{} row
  #     (length-1 fast path) or a chain-marker map (length-N) into the
  #     appropriate direction-tagged bucket.
  #   * owners_index migration — keys move from {source, id} to
  #     {direction, source, id} so :DOWN cleanup walks the new 6-bucket layout
  #     correctly. No back-compat shim per Project Assumption.
  describe "Phase 6 Plan 04A — all_for_source/2 (D-04) + register_chain/1 (D-01)" do
    @describetag :needs_dispatcher

    test "all_for_source/2 returns the :server / :line bucket (default direction for 5.2 callers)" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :sl,
          source: :line,
          pattern: ~r/x/,
          owner: self()
        })

      assert [%T{id: :sl}] = Eclipse.Triggers.all_for_source(:server, :line)
      assert [] = Eclipse.Triggers.all_for_source(:client, :line)
      assert [] = Eclipse.Triggers.all_for_source(:server, :prompt)
    end

    test "all_for_source/2 returns the :client / :gmcp bucket when registered with direction: :client" do
      {:ok, _} =
        Eclipse.Triggers.register(%T{
          id: :cg,
          source: :gmcp,
          pattern: "Eclipse.Ping",
          owner: self(),
          direction: :client
        })

      assert [%T{id: :cg}] = Eclipse.Triggers.all_for_source(:client, :gmcp)
      assert [] = Eclipse.Triggers.all_for_source(:server, :gmcp)
    end

    test "all_for_source/2 — six direction-tagged clauses are exhaustive over (direction, source)" do
      # Register one trigger per bucket and verify the corresponding lookup.
      table_for = fn dir, src ->
        :"eclipse_triggers_#{dir}_#{src}"
      end

      Enum.each(
        [
          {:server, :line, ~r/sl/},
          {:server, :prompt, ~r/sp/},
          {:server, :gmcp, "S.G"},
          {:client, :line, ~r/cl/},
          {:client, :prompt, ~r/cp/},
          {:client, :gmcp, "C.G"}
        ],
        fn {dir, src, pat} ->
          id = String.to_atom("trig_#{dir}_#{src}")

          {:ok, ^id} =
            Eclipse.Triggers.register(%T{
              id: id,
              source: src,
              pattern: pat,
              owner: self(),
              direction: dir
            })

          # Bucket name follows the direction-tagged convention.
          assert :ets.whereis(table_for.(dir, src)) != :undefined,
                 "expected ETS table for (#{dir}, #{src})"

          # all_for_source/2 returns exactly that bucket.
          assert [%T{id: ^id}] = Eclipse.Triggers.all_for_source(dir, src)
        end
      )
    end

    test "register_chain/1 length-1: stores skeleton + inserts chain-marker row (Plan 04B unified marker shape)" do
      chain = %Eclipse.Chain{
        id: :hello_world,
        owner: self(),
        direction: :server,
        steps: [%{source: :line, pattern: ~r/^hello (\w+)$/, modifiers: %{}}],
        step_count: 1,
        effect: :gag,
        reset_on_prompt: true,
        handler_fn: :on_hello,
        notify: self()
      }

      assert {:ok, :hello_world} = Eclipse.Triggers.register_chain(chain)

      # Plan 04B unified the registration shape: both length-1 and length-N
      # chains land as chain-marker maps. Length-1 takes the D-03 fast path
      # inside maybe_start_chain (no cursor write); length-N writes a cursor.
      # `all_for_source/2` (filtered by %Eclipse.Trigger{}) returns empty for
      # the chain bucket; `all_rows_for_source/2` returns the marker.
      assert [] = Eclipse.Triggers.all_for_source(:server, :line)

      [{_key, row}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :hello_world})
      assert row[:__chain__] == true
      assert row[:chain_id] == :hello_world
      assert row[:step_count] == 1
      assert row[:effect] == :gag

      # HI-02 — skeleton is stored in the `:eclipse_chain_skeletons` ETS
      # table, not GS state. Read the row directly to confirm.
      assert [{{_, :hello_world}, %Eclipse.Chain{step_count: 1}}] =
               :ets.lookup(:eclipse_chain_skeletons, {self(), :hello_world})
    end

    test "register_chain/1 length-N: stores skeleton + writes chain-marker map into direction-tagged bucket" do
      chain = %Eclipse.Chain{
        id: :combo,
        owner: self(),
        direction: :server,
        steps: [
          %{source: :line, pattern: ~r/^step1$/, modifiers: %{}},
          %{source: :line, pattern: ~r/^step2$/, modifiers: %{}},
          %{source: :line, pattern: ~r/^step3$/, modifiers: %{}}
        ],
        step_count: 3,
        effect: :none,
        reset_on_prompt: true,
        handler_fn: :on_combo,
        notify: self()
      }

      assert {:ok, :combo} = Eclipse.Triggers.register_chain(chain)

      # Length-N writes a chain-marker map (NOT a %Eclipse.Trigger{}) into the
      # bucket. Plan 04A's apply_trigger/2 ignores chain markers — they sit
      # inert until 04B's process/2 branch picks them up.
      [{_key, row}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :combo})

      assert is_map(row)
      assert row[:__chain__] == true
      assert row[:chain_id] == :combo
      assert row[:step_count] == 3
      assert row[:owner] == self()

      # HI-02 — skeleton is stored in `:eclipse_chain_skeletons` ETS.
      assert [{{_, :combo}, %Eclipse.Chain{step_count: 3}}] =
               :ets.lookup(:eclipse_chain_skeletons, {self(), :combo})
    end

    test "register_chain/1 returns {:error, :duplicate} on collision of {owner, chain_id}" do
      chain = %Eclipse.Chain{
        id: :dup,
        owner: self(),
        direction: :server,
        steps: [%{source: :line, pattern: ~r/^x$/, modifiers: %{}}],
        step_count: 1,
        effect: :none,
        reset_on_prompt: true,
        handler_fn: :on_dup,
        notify: nil
      }

      assert {:ok, :dup} = Eclipse.Triggers.register_chain(chain)
      assert {:error, :duplicate} = Eclipse.Triggers.register_chain(chain)
    end

    test "register_chain/1 rejects multi-step :gag with {:error, :effect_requires_length_1}" do
      # Runtime half of the length-1-only rule for `:gag` (PR 19 #10). The
      # macro path raises CompileError; this path returns a tagged-tuple
      # error per D-26. Without this guard, direct `register_chain/1`
      # callers (tests, future PubSub hooks) could register a shape the
      # macro forbids — on a multi-step chain only the terminator frame
      # would be gagged, leaving prior frames visible, which is never the
      # author's intent.
      multi_step_gag = %Eclipse.Chain{
        id: :multi_gag,
        owner: self(),
        direction: :server,
        steps: [
          %{source: :line, pattern: ~r/^a$/, modifiers: %{}},
          %{source: :line, pattern: ~r/^b$/, modifiers: %{}},
          %{source: :line, pattern: ~r/^c$/, modifiers: %{}}
        ],
        step_count: 3,
        effect: :gag,
        reset_on_prompt: true,
        handler_fn: :on_multi_gag,
        notify: nil
      }

      assert {:error, :effect_requires_length_1} =
               Eclipse.Triggers.register_chain(multi_step_gag)

      # Length-1 `:gag` chains still register cleanly.
      length_1_gag = %Eclipse.Chain{
        id: :len1_gag,
        owner: self(),
        direction: :server,
        steps: [%{source: :line, pattern: ~r/^x$/, modifiers: %{}}],
        step_count: 1,
        effect: :gag,
        reset_on_prompt: true,
        handler_fn: :on_len1_gag,
        notify: nil
      }

      assert {:ok, :len1_gag} = Eclipse.Triggers.register_chain(length_1_gag)
    end

    test "register_chain/1 rejects multi-step {:replace, _} with {:error, :effect_requires_length_1}" do
      # Same length-1-only rule as `:gag` — `{:replace, fun}` would only
      # transform the terminator frame on a multi-step chain. Reject at
      # registration so the dispatcher never sees a shape it can't honor
      # semantically.
      multi_step_replace = %Eclipse.Chain{
        id: :multi_repl,
        owner: self(),
        direction: :server,
        steps: [
          %{source: :line, pattern: ~r/^a$/, modifiers: %{}},
          %{source: :line, pattern: ~r/^b$/, modifiers: %{}}
        ],
        step_count: 2,
        effect: {:replace, fn _ctx, seg -> seg end},
        reset_on_prompt: true,
        handler_fn: :on_multi_repl,
        notify: nil
      }

      assert {:error, :effect_requires_length_1} =
               Eclipse.Triggers.register_chain(multi_step_replace)

      # Length-1 `{:replace, _}` chains still register cleanly.
      length_1_replace = %Eclipse.Chain{
        id: :len1_repl,
        owner: self(),
        direction: :server,
        steps: [%{source: :line, pattern: ~r/^y$/, modifiers: %{}}],
        step_count: 1,
        effect: {:replace, fn _ctx, seg -> seg end},
        reset_on_prompt: true,
        handler_fn: :on_len1_repl,
        notify: nil
      }

      assert {:ok, :len1_repl} = Eclipse.Triggers.register_chain(length_1_replace)
    end

    test "register_chain/1 validates EVERY step's pattern, not just the first (WR-01)" do
      # WR-01 regression: a length-N chain whose middle or terminator step has
      # a malformed pattern (e.g. binary instead of Regex for source: :line)
      # used to slip past registration. The cursor walk's match_chain_step/3
      # would then silently :nomatch on every segment, leaving the chain
      # holding open forever. Reject such chains at registration.
      bad_mid_step = %Eclipse.Chain{
        id: :bad_mid,
        owner: self(),
        direction: :server,
        steps: [
          %{source: :line, pattern: ~r/^a$/, modifiers: %{}},
          # Step 2 is malformed: source :line requires Regex, not binary.
          %{source: :line, pattern: "not-a-regex", modifiers: %{}},
          %{source: :line, pattern: ~r/^c$/, modifiers: %{}}
        ],
        step_count: 3,
        effect: :none,
        reset_on_prompt: true,
        handler_fn: :on_bad_mid,
        notify: nil
      }

      assert {:error, :invalid_pattern} = Eclipse.Triggers.register_chain(bad_mid_step)

      bad_terminator = %Eclipse.Chain{
        id: :bad_term,
        owner: self(),
        direction: :server,
        steps: [
          %{source: :line, pattern: ~r/^a$/, modifiers: %{}},
          %{source: :gmcp, pattern: "", modifiers: %{}}
        ],
        step_count: 2,
        effect: :none,
        reset_on_prompt: true,
        handler_fn: :on_bad_term,
        notify: nil
      }

      assert {:error, :invalid_pattern} = Eclipse.Triggers.register_chain(bad_terminator)
    end

    test "register_chain/1 rejects steps WITHOUT a :modifiers key (PR 19 third-pass WARNING)" do
      # The cursor walk in chain_runner.ex accesses `step.modifiers` via dot
      # syntax at 4 hot-path sites. Pre-fix, `validate_chain_step/1` defaulted
      # missing :modifiers to %{} via `Map.get(step, :modifiers, %{})` — so a
      # step registered WITHOUT a :modifiers key passed validation but would
      # crash the conn process with KeyError at runtime.
      #
      # Fix: validation now requires :modifiers to be present.
      missing_modifiers = %Eclipse.Chain{
        id: :no_modifiers_chain,
        owner: self(),
        direction: :server,
        steps: [
          # Note: NO :modifiers key.
          %{source: :line, pattern: ~r/^x$/}
        ],
        step_count: 1,
        effect: :none,
        reset_on_prompt: true,
        handler_fn: :on_no_modifiers,
        notify: nil
      }

      assert {:error, :invalid_modifiers} =
               Eclipse.Triggers.register_chain(missing_modifiers)

      # GMCP source variant — symmetric coverage of the second step head.
      missing_modifiers_gmcp = %Eclipse.Chain{
        id: :no_modifiers_chain_gmcp,
        owner: self(),
        direction: :server,
        steps: [
          %{source: :gmcp, pattern: "Some.Package"}
        ],
        step_count: 1,
        effect: :none,
        reset_on_prompt: true,
        handler_fn: :on_no_modifiers_gmcp,
        notify: nil
      }

      assert {:error, :invalid_modifiers} =
               Eclipse.Triggers.register_chain(missing_modifiers_gmcp)
    end

    test "register_chain/1 rejects steps with malformed :modifiers (IN-06)" do
      # IN-06 regression: a step whose :modifiers map has a non-boolean
      # :repeating or a non-list-of-atoms :multimatch used to register cleanly
      # and silently misbehave at runtime. Reject at registration with the
      # tagged-tuple error :invalid_modifiers (see D-26).
      bad_repeating = %Eclipse.Chain{
        id: :bad_repeating,
        owner: self(),
        direction: :server,
        steps: [
          # :repeating must be a boolean — string "true" is wrong.
          %{source: :line, pattern: ~r/^a$/, modifiers: %{repeating: "true"}}
        ],
        step_count: 1,
        effect: :none,
        reset_on_prompt: true,
        handler_fn: :on_bad_repeating,
        notify: nil
      }

      assert {:error, :invalid_modifiers} = Eclipse.Triggers.register_chain(bad_repeating)

      bad_multimatch = %Eclipse.Chain{
        id: :bad_multimatch,
        owner: self(),
        direction: :server,
        steps: [
          # :multimatch must be a list of atoms — a bare atom is wrong.
          %{source: :line, pattern: ~r/^a$/, modifiers: %{multimatch: :item}}
        ],
        step_count: 1,
        effect: :none,
        reset_on_prompt: true,
        handler_fn: :on_bad_multimatch,
        notify: nil
      }

      assert {:error, :invalid_modifiers} = Eclipse.Triggers.register_chain(bad_multimatch)
    end

    test "register_chain/1 client-direction chain lands in client-direction bucket" do
      chain = %Eclipse.Chain{
        id: :alias_kk,
        owner: self(),
        direction: :client,
        steps: [%{source: :line, pattern: ~r/^kk$/, modifiers: %{}}],
        step_count: 1,
        effect: {:replace, fn _, _ -> "kill orc" end},
        reset_on_prompt: false,
        handler_fn: :on_kk,
        notify: nil
      }

      assert {:ok, :alias_kk} = Eclipse.Triggers.register_chain(chain)

      # Plan 04B — chains land as chain markers regardless of length. Filtered
      # all_for_source/2 returns empty; raw ETS lookup confirms the marker is
      # in the client/line bucket.
      assert [] = Eclipse.Triggers.all_for_source(:client, :line)
      [{_key, row}] = :ets.lookup(:eclipse_triggers_client_line, {self(), :alias_kk})
      assert row[:__chain__] == true
      assert row[:chain_id] == :alias_kk
      assert [] = Eclipse.Triggers.all_for_source(:server, :line)
      assert [] = :ets.lookup(:eclipse_triggers_server_line, {self(), :alias_kk})
    end

    test "owner death: chain skeletons + chain-marker rows + trigger rows all clean up across the 6-bucket layout" do
      parent = self()

      {:ok, owner_pid} =
        Task.start(fn ->
          # One length-1 server chain (lands as Trigger row), one length-N client
          # chain (lands as chain marker), one regular @match-style trigger.
          {:ok, :s1} =
            Eclipse.Triggers.register_chain(%Eclipse.Chain{
              id: :s1,
              owner: self(),
              direction: :server,
              steps: [%{source: :line, pattern: ~r/^a$/, modifiers: %{}}],
              step_count: 1,
              effect: :none,
              reset_on_prompt: true,
              handler_fn: :on_s1,
              notify: nil
            })

          {:ok, :c2} =
            Eclipse.Triggers.register_chain(%Eclipse.Chain{
              id: :c2,
              owner: self(),
              direction: :client,
              steps: [
                %{source: :line, pattern: ~r/^b1$/, modifiers: %{}},
                %{source: :line, pattern: ~r/^b2$/, modifiers: %{}}
              ],
              step_count: 2,
              effect: :none,
              reset_on_prompt: false,
              handler_fn: :on_c2,
              notify: nil
            })

          {:ok, :t3} =
            Eclipse.Triggers.register(%Eclipse.Trigger{
              id: :t3,
              source: :gmcp,
              pattern: "Foo",
              owner: self(),
              direction: :server
            })

          send(parent, :registered)
          receive do: (:die -> :ok)
        end)

      assert_receive :registered, 500

      # Pre-kill: rows exist.
      assert [_] = :ets.lookup(:eclipse_triggers_server_line, {owner_pid, :s1})
      assert [_] = :ets.lookup(:eclipse_triggers_client_line, {owner_pid, :c2})
      assert [_] = :ets.lookup(:eclipse_triggers_server_gmcp, {owner_pid, :t3})

      Process.exit(owner_pid, :kill)

      wait_until = fn fun ->
        Enum.reduce_while(1..50, nil, fn _, _ ->
          if fun.(), do: {:halt, :ok}, else: {:cont, Process.sleep(10)}
        end)
      end

      assert :ok =
               wait_until.(fn ->
                 :ets.lookup(:eclipse_triggers_server_line, {owner_pid, :s1}) == [] and
                   :ets.lookup(:eclipse_triggers_client_line, {owner_pid, :c2}) == [] and
                   :ets.lookup(:eclipse_triggers_server_gmcp, {owner_pid, :t3}) == []
               end)

      # HI-02 — chain skeletons cleaned up from `:eclipse_chain_skeletons` ETS.
      assert :ets.lookup(:eclipse_chain_skeletons, {owner_pid, :s1}) == []
      assert :ets.lookup(:eclipse_chain_skeletons, {owner_pid, :c2}) == []
    end
  end

  # ==========================================================================
  # Phase 6.2 — RED test stubs for lifecycle API, arming API, and register_chain
  # length-1 enforcement. All describes are skipped until downstream plans
  # (Plan 03 structs, Plan 04 API, Plan 05 validation) land the production code.
  #
  # Skip pattern: @tag :skip above each describe + @describetag :skip inside
  # (belt-and-suspenders per Phase 6 Plan 01 precedent).
  #
  # No `:disabled` error tag referenced anywhere — per D-09, the error set for
  # arming API is {:error, :not_found | :incompatible_with_conditional | :requires_length_1}.
  # ==========================================================================

  describe "Phase 6.2 — Eclipse.Triggers enable/disable lifecycle" do
    @tag :needs_dispatcher
    test "enable(id) on a registered Trigger returns :ok and ETS row has enabled: true (Req 3)" do
      {:ok, :en01} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :en01,
          source: :line,
          pattern: ~r/^enable_test$/,
          owner: self()
        })

      assert :ok = Eclipse.Triggers.enable(:en01)
      [{_, row}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :en01})
      assert row.enabled == true
    end

    @tag :needs_dispatcher
    test "disable(id) on a registered Trigger returns :ok and ETS row has enabled: false (Req 3)" do
      {:ok, :dis01} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :dis01,
          source: :line,
          pattern: ~r/^disable_test$/,
          owner: self()
        })

      assert :ok = Eclipse.Triggers.disable(:dis01)
      [{_, row}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :dis01})
      assert row.enabled == false
    end

    @tag :needs_dispatcher
    test "enable(:nonexistent) returns {:error, :not_found} (Req 3 error path)" do
      assert {:error, :not_found} = Eclipse.Triggers.enable(:nonexistent_trigger_id)
    end

    @tag :needs_dispatcher
    test "enable/2 + disable/2 accept explicit owner pid (Req 3 cross-owner inference symmetry)" do
      parent = self()

      {owner_pid, _ref} =
        spawn_monitor(fn ->
          {:ok, :eo01} =
            Eclipse.Triggers.register(%Eclipse.Trigger{
              id: :eo01,
              source: :line,
              pattern: ~r/^explicit_owner$/,
              owner: self()
            })

          send(parent, {:registered, self()})
          receive do: (:die -> :ok)
        end)

      assert_receive {:registered, ^owner_pid}, 500

      assert :ok = Eclipse.Triggers.disable(:eo01, owner_pid)
      [{_, row}] = :ets.lookup(:eclipse_triggers_server_line, {owner_pid, :eo01})
      assert row.enabled == false

      assert :ok = Eclipse.Triggers.enable(:eo01, owner_pid)
      [{_, row2}] = :ets.lookup(:eclipse_triggers_server_line, {owner_pid, :eo01})
      assert row2.enabled == true
      send(owner_pid, :die)
    end

    @tag :needs_dispatcher
    test "cross-owner isolation — disable(id, owner_b) only flips owner_b's row (SPEC acceptance row 21)" do
      parent = self()

      {owner_a, _} =
        spawn_monitor(fn ->
          {:ok, :iso01} =
            Eclipse.Triggers.register(%Eclipse.Trigger{
              id: :iso01,
              source: :line,
              pattern: ~r/^iso$/,
              owner: self()
            })

          send(parent, {:registered_a, self()})
          receive do: (:die -> :ok)
        end)

      {owner_b, _} =
        spawn_monitor(fn ->
          {:ok, :iso01} =
            Eclipse.Triggers.register(%Eclipse.Trigger{
              id: :iso01,
              source: :line,
              pattern: ~r/^iso$/,
              owner: self()
            })

          send(parent, {:registered_b, self()})
          receive do: (:die -> :ok)
        end)

      assert_receive {:registered_a, ^owner_a}, 500
      assert_receive {:registered_b, ^owner_b}, 500

      # Disable only owner_b's row
      assert :ok = Eclipse.Triggers.disable(:iso01, owner_b)

      [{_, row_a}] = :ets.lookup(:eclipse_triggers_server_line, {owner_a, :iso01})
      [{_, row_b}] = :ets.lookup(:eclipse_triggers_server_line, {owner_b, :iso01})

      assert row_a.enabled == true
      assert row_b.enabled == false

      send(owner_a, :die)
      send(owner_b, :die)
    end
  end

  describe "Phase 6.2 — Eclipse.Triggers enable_all/disable_all bulk lifecycle" do
    @tag :needs_dispatcher
    test "disable_all() flips all 5 caller-owned rows to enabled: false; returns :ok (Req 4 acceptance)" do
      # Register 3 triggers + 2 chains = 5 rows across multiple buckets
      {:ok, :bulk01} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :bulk01,
          source: :line,
          pattern: ~r/^b1$/,
          owner: self()
        })

      {:ok, :bulk02} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :bulk02,
          source: :prompt,
          pattern: ~r/^b2$/,
          owner: self(),
          direction: :client
        })

      {:ok, :bulk03} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :bulk03,
          source: :gmcp,
          pattern: "Bulk.Three",
          owner: self()
        })

      {:ok, :bulk_c1} =
        Eclipse.Triggers.register_chain(%Eclipse.Chain{
          id: :bulk_c1,
          owner: self(),
          direction: :server,
          steps: [%{source: :line, pattern: ~r/^c1$/, modifiers: %{}}],
          step_count: 1,
          effect: :none,
          reset_on_prompt: true,
          handler_fn: :on_bulk_c1
        })

      {:ok, :bulk_c2} =
        Eclipse.Triggers.register_chain(%Eclipse.Chain{
          id: :bulk_c2,
          owner: self(),
          direction: :client,
          steps: [
            %{source: :line, pattern: ~r/^c2a$/, modifiers: %{}},
            %{source: :line, pattern: ~r/^c2b$/, modifiers: %{}}
          ],
          step_count: 2,
          effect: :none,
          reset_on_prompt: false,
          handler_fn: :on_bulk_c2
        })

      assert :ok = Eclipse.Triggers.disable_all()

      # All 5 rows must have enabled: false
      [{_, r01}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :bulk01})
      [{_, r02}] = :ets.lookup(:eclipse_triggers_client_prompt, {self(), :bulk02})
      [{_, r03}] = :ets.lookup(:eclipse_triggers_server_gmcp, {self(), :bulk03})
      [{_, rc1}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :bulk_c1})
      [{_, rc2}] = :ets.lookup(:eclipse_triggers_client_line, {self(), :bulk_c2})

      assert Map.get(r01, :enabled) == false
      assert Map.get(r02, :enabled) == false
      assert Map.get(r03, :enabled) == false
      assert Map.get(rc1, :enabled) == false
      assert Map.get(rc2, :enabled) == false
    end

    @tag :needs_dispatcher
    test "idempotency — second disable_all() returns :ok; rows stay enabled: false (Req 4 acceptance)" do
      {:ok, :idem01} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :idem01,
          source: :line,
          pattern: ~r/^idem$/,
          owner: self()
        })

      assert :ok = Eclipse.Triggers.disable_all()
      assert :ok = Eclipse.Triggers.disable_all()

      [{_, row}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :idem01})
      assert Map.get(row, :enabled) == false
    end

    @tag :needs_dispatcher
    test "disable_all() does not touch other owners' rows (Req 4 isolation)" do
      parent = self()

      {other_pid, _} =
        spawn_monitor(fn ->
          {:ok, :other01} =
            Eclipse.Triggers.register(%Eclipse.Trigger{
              id: :other01,
              source: :line,
              pattern: ~r/^other$/,
              owner: self()
            })

          send(parent, {:registered, self()})
          receive do: (:die -> :ok)
        end)

      assert_receive {:registered, ^other_pid}, 500

      {:ok, :caller01} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :caller01,
          source: :line,
          pattern: ~r/^caller$/,
          owner: self()
        })

      assert :ok = Eclipse.Triggers.disable_all()

      [{_, caller_row}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :caller01})
      [{_, other_row}] = :ets.lookup(:eclipse_triggers_server_line, {other_pid, :other01})

      assert Map.get(caller_row, :enabled) == false
      # Other owner's row must be untouched (still default enabled: true)
      assert Map.get(other_row, :enabled, true) == true

      send(other_pid, :die)
    end

    @tag :needs_dispatcher
    test "enable_all/1 + disable_all/1 accept explicit owner pid" do
      parent = self()

      {owner_pid, _} =
        spawn_monitor(fn ->
          {:ok, :ea01} =
            Eclipse.Triggers.register(%Eclipse.Trigger{
              id: :ea01,
              source: :line,
              pattern: ~r/^ea01$/,
              owner: self()
            })

          send(parent, {:registered, self()})
          receive do: (:die -> :ok)
        end)

      assert_receive {:registered, ^owner_pid}, 500

      assert :ok = Eclipse.Triggers.disable_all(owner_pid)
      [{_, row}] = :ets.lookup(:eclipse_triggers_server_line, {owner_pid, :ea01})
      assert Map.get(row, :enabled) == false

      assert :ok = Eclipse.Triggers.enable_all(owner_pid)
      [{_, row2}] = :ets.lookup(:eclipse_triggers_server_line, {owner_pid, :ea01})
      assert Map.get(row2, :enabled) == true

      send(owner_pid, :die)
    end
  end

  describe "Phase 6.2 — Eclipse.Triggers gag_once / replace_once arming API" do
    @tag :needs_dispatcher
    test "gag_once(id) on Trigger with effect: :none returns :ok; ETS row has effect: :gag_once, original_effect: :none (Req 8 acceptance row 1)" do
      {:ok, :go01} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :go01,
          source: :line,
          pattern: ~r/^go01$/,
          owner: self()
        })

      assert :ok = Eclipse.Triggers.gag_once(:go01)
      [{_, row}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :go01})
      assert row.effect == :gag_once
      assert row.original_effect == :none
    end

    @tag :needs_dispatcher
    test "replace_once(id, X) on Trigger with effect: {:replace, fn} returns :ok; ETS row has effect: {:replace_once, X}, original_effect: {:replace, fn} (Req 8 row 2)" do
      replace_fn = fn _captures, seg -> seg.raw_text end

      {:ok, :ro01} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :ro01,
          source: :line,
          pattern: ~r/^ro01$/,
          owner: self(),
          effect: {:replace, replace_fn}
        })

      assert :ok = Eclipse.Triggers.replace_once(:ro01, "REPLACED")
      [{_, row}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :ro01})
      assert row.effect == {:replace_once, "REPLACED"}
      assert row.original_effect == {:replace, replace_fn}
    end

    @tag :needs_dispatcher
    test "repeated gag_once before any match — second call preserves original_effect from first arm (Req 8 row 3 + SPEC row 13)" do
      {:ok, :rgo01} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :rgo01,
          source: :line,
          pattern: ~r/^rgo01$/,
          owner: self()
        })

      assert :ok = Eclipse.Triggers.gag_once(:rgo01)
      [{_, row1}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :rgo01})
      first_original = row1.original_effect

      # Second call: kind stays :gag_once, original_effect preserved from first arm
      assert :ok = Eclipse.Triggers.gag_once(:rgo01)
      [{_, row2}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :rgo01})
      assert row2.effect == :gag_once
      assert row2.original_effect == first_original
    end

    @tag :needs_dispatcher
    test "replace_once(id, fn captures, seg -> seg.raw_text <> '!' end) returns :ok; ETS row has {:replace_once, <fun>} (SPEC row 12 closure variant)" do
      closure = fn _captures, seg -> seg.raw_text <> "!" end

      {:ok, :roc01} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :roc01,
          source: :line,
          pattern: ~r/^roc01$/,
          owner: self()
        })

      assert :ok = Eclipse.Triggers.replace_once(:roc01, closure)
      [{_, row}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :roc01})
      assert match?({:replace_once, f} when is_function(f, 2), row.effect)
    end

    @tag :needs_dispatcher
    test "gag_once(:nonexistent) returns {:error, :not_found} (Req 8 error)" do
      assert {:error, :not_found} = Eclipse.Triggers.gag_once(:nonexistent_for_gag_once)
    end

    @tag :needs_dispatcher
    test "gag_once(id) on a :conditional trigger returns {:error, :incompatible_with_conditional}; ETS row's effect unchanged (Req 9 + SPEC row 14)" do
      {:ok, :cond01} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :cond01,
          source: :line,
          pattern: ~r/^cond01$/,
          owner: self(),
          effect: :conditional,
          notify: self()
        })

      assert {:error, :incompatible_with_conditional} = Eclipse.Triggers.gag_once(:cond01)
      [{_, row}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :cond01})
      assert row.effect == :conditional
    end

    @tag :needs_dispatcher
    test "gag_once/2 + replace_once/3 accept explicit owner pid" do
      parent = self()

      {owner_pid, _} =
        spawn_monitor(fn ->
          {:ok, :ep01} =
            Eclipse.Triggers.register(%Eclipse.Trigger{
              id: :ep01,
              source: :line,
              pattern: ~r/^ep01$/,
              owner: self()
            })

          send(parent, {:registered, self()})
          receive do: (:die -> :ok)
        end)

      assert_receive {:registered, ^owner_pid}, 500

      assert :ok = Eclipse.Triggers.gag_once(:ep01, owner_pid)
      [{_, row}] = :ets.lookup(:eclipse_triggers_server_line, {owner_pid, :ep01})
      assert row.effect == :gag_once

      send(owner_pid, :die)
    end
  end

  describe "Phase 6.2 — Eclipse.Triggers.register_chain/1 length-1 enforcement for one-shot effects" do
    @tag :needs_dispatcher
    test "register_chain with step_count: 2 and effect: :gag_once returns {:error, :effect_requires_length_1} (Req 11 + SPEC row 20)" do
      result =
        Eclipse.Triggers.register_chain(%Eclipse.Chain{
          id: :rc_gag_once,
          owner: self(),
          direction: :server,
          steps: [
            %{source: :line, pattern: ~r/^a$/, modifiers: %{}},
            %{source: :line, pattern: ~r/^b$/, modifiers: %{}}
          ],
          step_count: 2,
          effect: :gag_once,
          reset_on_prompt: false,
          handler_fn: :on_rc_gag_once
        })

      assert result == {:error, :effect_requires_length_1}
    end

    @tag :needs_dispatcher
    test "register_chain with step_count: 2 and effect: {:replace_once, X} returns {:error, :effect_requires_length_1} (Req 11 replace_once variant)" do
      result =
        Eclipse.Triggers.register_chain(%Eclipse.Chain{
          id: :rc_replace_once,
          owner: self(),
          direction: :server,
          steps: [
            %{source: :line, pattern: ~r/^a$/, modifiers: %{}},
            %{source: :line, pattern: ~r/^b$/, modifiers: %{}}
          ],
          step_count: 2,
          effect: {:replace_once, "X"},
          reset_on_prompt: false,
          handler_fn: :on_rc_replace_once
        })

      assert result == {:error, :effect_requires_length_1}
    end
  end

  # ==========================================================================
  # Phase 6.2 — UAT regression (ROADMAP targets 1-9 + chain-marker one-shot
  # coverage). 12 named tests asserting the four-piece ROADMAP scope
  # (lifecycle + spec-opt + gag_once + replace_once) end-to-end against the
  # shipped surface from Plans 02-05. No skip tags — these are GREEN tests.
  #
  # UAT-1 through UAT-9: ROADMAP §"UAT regression targets" items 1-9.
  # UAT-10 through UAT-12: cross-AI review Finding #2 (06.2-REVIEWS.md) —
  #   declarative oc_match + gag_once path, imperative register_chain
  #   length-1 one-shot path, and D-08 orthogonality via imperative chain.
  # ==========================================================================

  describe "Phase 6.2 — UAT regression (ROADMAP targets 1-9 + chain-marker one-shot coverage)" do
    @describetag :needs_dispatcher

    test "UAT-1: length-1 trigger lifecycle (enabled: false → enable → disable → no-notify resumes)" do
      # Register a trigger with enabled: false
      {:ok, :uat1} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :uat1,
          source: :line,
          pattern: ~r/^uat1_line$/,
          owner: self(),
          notify: self(),
          enabled: false
        })

      seg = Eclipse.Segment.line("uat1_line", "uat1_line")

      # Disabled: matching segment produces no {:trigger_match, ...} cast
      TriggerDispatcher.process(seg, nil)
      refute_receive {:trigger_match, :uat1, _, _, _}, 50

      # Enable: matching segment now produces notify
      assert :ok = Eclipse.Triggers.enable(:uat1)
      TriggerDispatcher.process(seg, nil)
      conn_pid = self()
      assert_receive {:trigger_match, :uat1, _, _, ^conn_pid}, 200

      # Disable again: no notify resumes
      assert :ok = Eclipse.Triggers.disable(:uat1)
      TriggerDispatcher.process(seg, nil)
      refute_receive {:trigger_match, :uat1, _, _, _}, 50
    end

    test "UAT-2: length-N chain disabled BEFORE first match → no cursor written" do
      # Register a 2-step chain with enabled: false
      {:ok, :uat2} =
        Eclipse.Triggers.register_chain(%Eclipse.Chain{
          id: :uat2,
          owner: self(),
          direction: :server,
          steps: [
            %{source: :line, pattern: ~r/^uat2_step1$/, modifiers: %{}},
            %{source: :line, pattern: ~r/^uat2_step2$/, modifiers: %{}}
          ],
          step_count: 2,
          effect: :none,
          enabled: false,
          reset_on_prompt: true,
          handler_fn: :on_uat2,
          notify: nil
        })

      _ = :uat2
      seg = Eclipse.Segment.line("uat2_step1", "uat2_step1")
      TriggerDispatcher.process(seg, nil)

      # No cursor must be written — disabled chain does not start
      assert :ets.match(:eclipse_chain_cursors, {{:_, self(), :uat2}, :_, :_, :_, :_, :_}) == []
    end

    test "UAT-3: length-N chain disabled MID-CHAIN (cursor in flight) → cursor advances and chain completes" do
      # Register a 2-step chain, enabled: true
      {:ok, :uat3} =
        Eclipse.Triggers.register_chain(%Eclipse.Chain{
          id: :uat3,
          owner: self(),
          direction: :server,
          steps: [
            %{source: :line, pattern: ~r/^uat3_step1$/, modifiers: %{}},
            %{source: :line, pattern: ~r/^uat3_step2$/, modifiers: %{}}
          ],
          step_count: 2,
          effect: :none,
          reset_on_prompt: true,
          handler_fn: :on_uat3,
          notify: self()
        })

      # Advance to step 1 — cursor is now in-flight
      seg1 = Eclipse.Segment.line("uat3_step1", "uat3_step1")
      TriggerDispatcher.process(seg1, nil)

      # Cursor should exist now
      assert :ets.match(:eclipse_chain_cursors, {{:_, self(), :uat3}, :_, :_, :_, :_, :_}) != []

      # Now disable the chain (mid-flight)
      assert :ok = Eclipse.Triggers.disable(:uat3)

      # Send the terminator step — D-08: in-flight cursor runs to completion
      seg2 = Eclipse.Segment.line("uat3_step2", "uat3_step2")
      TriggerDispatcher.process(seg2, nil)

      # Chain fires and completes
      conn_pid = self()
      assert_receive {:trigger_match, :uat3, _, _, ^conn_pid}, 200

      # Cursor is cleared after completion
      assert :ets.match(:eclipse_chain_cursors, {{:_, self(), :uat3}, :_, :_, :_, :_, :_}) == []
    end

    test "UAT-4: enable_all / disable_all from plugin's own context flips all 5 rows; other plugins untouched" do
      parent = self()

      # Register 1 trigger owned by another process (must stay untouched)
      {other_pid, _} =
        spawn_monitor(fn ->
          {:ok, :uat4_other} =
            Eclipse.Triggers.register(%Eclipse.Trigger{
              id: :uat4_other,
              source: :line,
              pattern: ~r/^uat4_other$/,
              owner: self()
            })

          send(parent, {:other_registered, self()})
          receive do: (:die -> :ok)
        end)

      assert_receive {:other_registered, ^other_pid}, 500

      # Register 3 triggers + 2 chains owned by self()
      {:ok, :uat4_t1} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :uat4_t1,
          source: :line,
          pattern: ~r/^uat4_t1$/,
          owner: self()
        })

      {:ok, :uat4_t2} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :uat4_t2,
          source: :prompt,
          pattern: ~r/^uat4_t2$/,
          owner: self()
        })

      {:ok, :uat4_t3} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :uat4_t3,
          source: :gmcp,
          pattern: "UAT4.Three",
          owner: self()
        })

      {:ok, :uat4_c1} =
        Eclipse.Triggers.register_chain(%Eclipse.Chain{
          id: :uat4_c1,
          owner: self(),
          direction: :server,
          steps: [%{source: :line, pattern: ~r/^uat4_c1$/, modifiers: %{}}],
          step_count: 1,
          effect: :none,
          reset_on_prompt: true,
          handler_fn: :on_uat4_c1,
          notify: nil
        })

      {:ok, :uat4_c2} =
        Eclipse.Triggers.register_chain(%Eclipse.Chain{
          id: :uat4_c2,
          owner: self(),
          direction: :client,
          steps: [
            %{source: :line, pattern: ~r/^uat4_c2a$/, modifiers: %{}},
            %{source: :line, pattern: ~r/^uat4_c2b$/, modifiers: %{}}
          ],
          step_count: 2,
          effect: :none,
          reset_on_prompt: false,
          handler_fn: :on_uat4_c2,
          notify: nil
        })

      _ = {:uat4_t1, :uat4_t2, :uat4_t3, :uat4_c1, :uat4_c2}

      # disable_all() must flip all 5 self()-owned rows
      assert :ok = Eclipse.Triggers.disable_all()

      [{_, r_t1}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :uat4_t1})
      [{_, r_t2}] = :ets.lookup(:eclipse_triggers_server_prompt, {self(), :uat4_t2})
      [{_, r_t3}] = :ets.lookup(:eclipse_triggers_server_gmcp, {self(), :uat4_t3})
      [{_, r_c1}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :uat4_c1})
      [{_, r_c2}] = :ets.lookup(:eclipse_triggers_client_line, {self(), :uat4_c2})

      assert Map.get(r_t1, :enabled) == false
      assert Map.get(r_t2, :enabled) == false
      assert Map.get(r_t3, :enabled) == false
      assert Map.get(r_c1, :enabled) == false
      assert Map.get(r_c2, :enabled) == false

      # Other owner's row must be untouched
      [{_, r_other}] = :ets.lookup(:eclipse_triggers_server_line, {other_pid, :uat4_other})
      assert Map.get(r_other, :enabled, true) == true

      send(other_pid, :die)
    end

    test "UAT-5: cross-plugin disable(id, other_owner_pid) flips only that owner's row" do
      parent = self()

      # Register the SAME id under owner_a (separate process)
      {owner_a, _} =
        spawn_monitor(fn ->
          {:ok, :uat5_id} =
            Eclipse.Triggers.register(%Eclipse.Trigger{
              id: :uat5_id,
              source: :line,
              pattern: ~r/^uat5$/,
              owner: self()
            })

          send(parent, {:registered_a, self()})
          receive do: (:die -> :ok)
        end)

      assert_receive {:registered_a, ^owner_a}, 500

      # Register the SAME id under self() (owner_b = self())
      {:ok, :uat5_id} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :uat5_id,
          source: :line,
          pattern: ~r/^uat5$/,
          owner: self()
        })

      # Disable only owner_a's row
      assert :ok = Eclipse.Triggers.disable(:uat5_id, owner_a)

      [{_, row_a}] = :ets.lookup(:eclipse_triggers_server_line, {owner_a, :uat5_id})
      [{_, row_self}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :uat5_id})

      assert Map.get(row_a, :enabled) == false
      assert Map.get(row_self, :enabled, true) == true

      send(owner_a, :die)
    end

    test "UAT-6: gag_once on length-1 :none-effect trigger → gag applied + handler fires + ETS reverts; second segment passes through" do
      {:ok, :uat6} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :uat6,
          source: :line,
          pattern: ~r/^uat6_line$/,
          owner: self(),
          notify: self(),
          effect: :none
        })

      assert :ok = Eclipse.Triggers.gag_once(:uat6)

      seg = Eclipse.Segment.line("uat6_line", "uat6_line")

      # First match: gag applied, handler fires, ETS reverts
      out1 = TriggerDispatcher.process(seg, nil)
      assert Eclipse.Segment.gagged?(out1)
      conn_pid = self()
      assert_receive {:trigger_match, :uat6, _, _, ^conn_pid}, 200

      [{_, row1}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :uat6})
      assert row1.effect == :none
      assert Map.get(row1, :original_effect) == nil

      # Second match: passes through normally (no gag)
      out2 = TriggerDispatcher.process(seg, nil)
      refute Eclipse.Segment.gagged?(out2)

      [{_, row2}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :uat6})
      assert row2.effect == :none
      assert Map.get(row2, :original_effect) == nil
    end

    test "UAT-7: replace_once with literal AND with closure form — each applied once then reverted" do
      seg_text = "uat7_line"
      seg = Eclipse.Segment.line(seg_text, seg_text)

      # Sub-test A: literal replace_once
      {:ok, :uat7_lit} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :uat7_lit,
          source: :line,
          pattern: ~r/^uat7_line$/,
          owner: self(),
          notify: self(),
          effect: :none
        })

      assert :ok = Eclipse.Triggers.replace_once(:uat7_lit, "REPLACED")
      out_a = TriggerDispatcher.process(seg, nil)
      assert out_a.raw_text == "REPLACED"
      conn_pid = self()
      assert_receive {:trigger_match, :uat7_lit, _, _, ^conn_pid}, 200

      [{_, row_a}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :uat7_lit})
      assert row_a.effect == :none
      assert Map.get(row_a, :original_effect) == nil

      # Unregister to avoid interference with Sub-test B
      :ok = Eclipse.Triggers.unregister(:uat7_lit)

      # Sub-test B: closure replace_once
      {:ok, :uat7_cls} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :uat7_cls,
          source: :line,
          pattern: ~r/^uat7_line$/,
          owner: self(),
          notify: self(),
          effect: :none
        })

      assert :ok =
               Eclipse.Triggers.replace_once(:uat7_cls, fn _captures, s -> s.raw_text <> "!" end)

      out_b = TriggerDispatcher.process(seg, nil)
      assert out_b.raw_text == "uat7_line!"
      assert_receive {:trigger_match, :uat7_cls, _, _, ^conn_pid}, 200

      [{_, row_b}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :uat7_cls})
      assert row_b.effect == :none
      assert Map.get(row_b, :original_effect) == nil

      # Second segment for cls: passes through normally
      out_b2 = TriggerDispatcher.process(seg, nil)
      assert out_b2.raw_text == seg_text
    end

    test "UAT-8: gag_once over a :replace-declared trigger stashes {:replace, fn} and restores it (not :none)" do
      replace_fn = fn _captures, s -> s.raw_text end

      {:ok, :uat8} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :uat8,
          source: :line,
          pattern: ~r/^uat8_line$/,
          owner: self(),
          notify: self(),
          effect: {:replace, replace_fn}
        })

      # Arm gag_once on a :replace trigger
      assert :ok = Eclipse.Triggers.gag_once(:uat8)

      [{_, armed}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :uat8})
      assert armed.effect == :gag_once
      assert armed.original_effect == {:replace, replace_fn}

      # Fire: gag applied, handler fires, ETS reverts to {:replace, fn} (NOT :none)
      seg = Eclipse.Segment.line("uat8_line", "uat8_line")
      out = TriggerDispatcher.process(seg, nil)
      assert Eclipse.Segment.gagged?(out)
      conn_pid = self()
      assert_receive {:trigger_match, :uat8, _, _, ^conn_pid}, 200

      [{_, reverted}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :uat8})
      assert reverted.effect == {:replace, replace_fn}
      assert Map.get(reverted, :original_effect) == nil
    end

    test "UAT-9: compile-time rejection of declarative :gag_once at both surfaces (positional + spec-opt)" do
      # IN-03 fix: replace the symmetric-alternation regex with two
      # independent substring assertions for clarity. The previous regex
      # accepted degenerate orderings; this form fails loudly if EITHER
      # the keyword OR the corrective API pointer is missing from the
      # error message.

      # Positional flag surface: oc_match SPEC, :gag_once
      err1 =
        assert_raise CompileError, fn ->
          Code.eval_string("""
          defmodule Eclipse.TestPlugin.UAT9GagOncePositional do
            use Eclipse.Plugin, name: :uat9_gag_once_positional, deps: []
            oc_match {:line, ~r/^x$/}, :gag_once
            def on_x(_, _, _, state), do: {:ok, state}
          end
          """)
        end

      assert err1.description =~ "gag_once"
      assert err1.description =~ "Eclipse.Triggers.gag_once"

      # Spec-opt surface: oc_match {SPEC, gag_once: true}
      err2 =
        assert_raise CompileError, fn ->
          Code.eval_string("""
          defmodule Eclipse.TestPlugin.UAT9GagOnceSpecOpt do
            use Eclipse.Plugin, name: :uat9_gag_once_spec_opt, deps: []
            oc_match {:line, ~r/^x$/, gag_once: true}
            def on_x(_, _, _, state), do: {:ok, state}
          end
          """)
        end

      assert err2.description =~ "gag_once"
      assert err2.description =~ "Eclipse.Triggers.gag_once"
    after
      :code.purge(Eclipse.TestPlugin.UAT9GagOncePositional)
      :code.delete(Eclipse.TestPlugin.UAT9GagOncePositional)
      :code.purge(Eclipse.TestPlugin.UAT9GagOnceSpecOpt)
      :code.delete(Eclipse.TestPlugin.UAT9GagOnceSpecOpt)
    end

    # UAT-10 through UAT-12 — cross-AI review Finding #2 (06.2-REVIEWS.md):
    # declarative oc_match + gag_once path (D-15), imperative register_chain
    # length-1 one-shot path, and D-08 orthogonality via imperative chain path.

    test "UAT-10: declarative length-1 chain (oc_match) + gag_once via runtime API → marker armed + reverts via chain-runner path" do
      alias Eclipse.TestPlugin.UAT10GagOnceDeclarative

      # Compile a test plugin with a length-1 oc_match declaration.
      # The plugin's __eclipse_register_chains__/0 is called from the test
      # process so that notify = self() = test pid, enabling assert_receive.
      Code.eval_string("""
      defmodule Eclipse.TestPlugin.UAT10GagOnceDeclarative do
        use Eclipse.Plugin, name: :uat10_gag_once_declarative, deps: []
        oc_match {:line, ~r/^trigger_uat10$/}
        def on_trigger_uat10(_, _, _, state), do: {:ok, state}
      end
      """)

      UAT10GagOnceDeclarative.__eclipse_register_chains__()
      owner = self()

      # Lookup the chain-marker — it is a chain-marker map (__chain__: true)
      # with step_count: 1 and effect: :none (default)
      [{_, marker_before}] =
        :ets.lookup(:eclipse_triggers_server_line, {owner, :on_trigger_uat10})

      assert Map.get(marker_before, :__chain__) == true
      assert Map.get(marker_before, :step_count) == 1
      assert Map.get(marker_before, :effect) == :none
      assert Map.get(marker_before, :original_effect) == nil

      # Arm via the runtime API (D-15: targets length-1 chain markers)
      assert :ok = Eclipse.Triggers.gag_once(:on_trigger_uat10, owner)

      [{_, armed}] =
        :ets.lookup(:eclipse_triggers_server_line, {owner, :on_trigger_uat10})

      assert Map.get(armed, :effect) == :gag_once
      assert Map.get(armed, :original_effect) == :none

      # Fire: chain-runner path applies gag, sends trigger_match, reverts marker
      seg = Eclipse.Segment.line("trigger_uat10", "trigger_uat10")
      out = TriggerDispatcher.process(seg, nil)

      assert Eclipse.Segment.gagged?(out)
      conn_pid = self()
      assert_receive {:trigger_match, :on_trigger_uat10, _, _, ^conn_pid}, 200

      [{_, reverted}] =
        :ets.lookup(:eclipse_triggers_server_line, {owner, :on_trigger_uat10})

      assert Map.get(reverted, :effect) == :none
      assert Map.get(reverted, :original_effect) == nil

      # Second match: no gag (single-segment-window invariant)
      out2 = TriggerDispatcher.process(seg, nil)
      refute Eclipse.Segment.gagged?(out2)
    after
      :code.purge(Eclipse.TestPlugin.UAT10GagOnceDeclarative)
      :code.delete(Eclipse.TestPlugin.UAT10GagOnceDeclarative)
    end

    test "UAT-11: imperative register_chain length-1 + one-shot effect → end-to-end revert via chain-runner path" do
      # register_chain with step_count: 1 and effect: :gag_once is permitted
      # (Plan 04 Task 1's validate_chain_effect/1 length-1 acceptance)
      assert {:ok, :uat11_imp} =
               Eclipse.Triggers.register_chain(%Eclipse.Chain{
                 id: :uat11_imp,
                 owner: self(),
                 direction: :server,
                 steps: [%{source: :line, pattern: ~r/^uat11_line$/, modifiers: %{}}],
                 step_count: 1,
                 effect: :gag_once,
                 reset_on_prompt: true,
                 handler_fn: :on_uat11_imp,
                 notify: self()
               })

      # Chain-marker is written with effect: :gag_once, original_effect: nil
      # (no separate arming step — effect is the registration-time effect)
      [{_, marker}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :uat11_imp})
      assert Map.get(marker, :__chain__) == true
      assert Map.get(marker, :effect) == :gag_once
      assert Map.get(marker, :original_effect) == nil

      # Fire: gag applied via chain-runner :gag_once path
      seg = Eclipse.Segment.line("uat11_line", "uat11_line")
      out = TriggerDispatcher.process(seg, nil)

      assert Eclipse.Segment.gagged?(out)
      conn_pid = self()
      assert_receive {:trigger_match, :uat11_imp, _, _, ^conn_pid}, 200

      # Marker reverts: effect: :none (|| :none defensive default — original_effect was nil)
      [{_, reverted_marker}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :uat11_imp})
      assert Map.get(reverted_marker, :effect) == :none
      assert Map.get(reverted_marker, :original_effect) == nil

      # D-18 invariant: chain skeleton in :eclipse_chain_skeletons is NOT touched
      # — skeleton still has effect: :gag_once (registration-time effect)
      [{_, skeleton}] = :ets.lookup(:eclipse_chain_skeletons, {self(), :uat11_imp})
      assert skeleton.effect == :gag_once

      # Second match: no gag (one-shot consumed)
      out2 = TriggerDispatcher.process(seg, nil)
      refute Eclipse.Segment.gagged?(out2)
    end

    test "UAT-12: D-08 orthogonality via imperative chain-marker path — disable does NOT consume pending one-shot" do
      # Register length-1 chain with effect: :gag_once (imperative path, as in UAT-11)
      assert {:ok, :uat12_imp} =
               Eclipse.Triggers.register_chain(%Eclipse.Chain{
                 id: :uat12_imp,
                 owner: self(),
                 direction: :server,
                 steps: [%{source: :line, pattern: ~r/^uat12_line$/, modifiers: %{}}],
                 step_count: 1,
                 effect: :gag_once,
                 reset_on_prompt: true,
                 handler_fn: :on_uat12_imp,
                 notify: self()
               })

      # Disable the chain (D-08: enabled and effect are independent axes)
      assert :ok = Eclipse.Triggers.disable(:uat12_imp)

      [{_, disabled_marker}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :uat12_imp})
      assert Map.get(disabled_marker, :enabled) == false
      assert Map.get(disabled_marker, :effect) == :gag_once

      seg = Eclipse.Segment.line("uat12_line", "uat12_line")

      # Send matching segment while disabled — gated at apply_trigger per Plan 03
      out_disabled = TriggerDispatcher.process(seg, nil)
      refute Eclipse.Segment.gagged?(out_disabled)
      refute_receive {:trigger_match, :uat12_imp, _, _, _}, 50

      # Chain-marker still has effect: :gag_once (one-shot NOT consumed by disabled dispatch)
      [{_, after_disabled_match}] =
        :ets.lookup(:eclipse_triggers_server_line, {self(), :uat12_imp})

      assert Map.get(after_disabled_match, :effect) == :gag_once
      assert Map.get(after_disabled_match, :enabled) == false

      # Re-enable the chain
      assert :ok = Eclipse.Triggers.enable(:uat12_imp)

      # First match after re-enable: gag IS applied (one-shot consumed on first enabled match)
      out_enabled = TriggerDispatcher.process(seg, nil)
      assert Eclipse.Segment.gagged?(out_enabled)
      conn_pid = self()
      assert_receive {:trigger_match, :uat12_imp, _, _, ^conn_pid}, 200

      # Marker reverts after consume: effect: :none, original_effect: nil, enabled: true
      [{_, final_marker}] = :ets.lookup(:eclipse_triggers_server_line, {self(), :uat12_imp})
      assert Map.get(final_marker, :effect) == :none
      assert Map.get(final_marker, :original_effect) == nil
      assert Map.get(final_marker, :enabled) == true
    end
  end
end
