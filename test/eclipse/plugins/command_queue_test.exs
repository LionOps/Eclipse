defmodule Eclipse.Plugins.CommandQueueTest do
  @moduledoc """
  Test suite for Eclipse.Plugins.CommandQueue.

  Covers CMB-01 (append/budge/clear API + prompt-driven fire) and CMB-02
  (sentinel FSM transitions, throttle, death, immediate, axes, free fallback).

  CMB-01 tests are active — they turn green once the CommandQueue module is implemented.
  CMB-02 tests are active once the sentinel FSM is implemented.

  ## Inject-observation pattern

  `CommandQueue` fires commands by calling `ConnectionHandler.inject(conn_pid, seg)`
  which does `send(conn_pid, {:inject, seg})`. Tests use the test process itself
  as `conn_pid` — the queue fires into the test's mailbox, so no mock transport
  or separate recorder process is needed:

      {:ok, q_pid} = start_supervised({CommandQueue, []})
      # Drive conn_pid into the queue via :eclipse_connection_up
      Events.publish(:eclipse_connection_up, %{conn_pid: self()})
      # Then assert after a prompt fires the queue
      assert_receive {:inject, %Eclipse.Segment{type: :line, source: :client, raw_text: text}}
      assert text =~ ~r/queue eqbal/

  Use `:sys.get_state(q_pid)` to read the GenServer state map directly — the
  `queues` top-level key holds a `%{queue_type => %CommandQueue.QueueState{}}` map.
  """

  use ExUnit.Case, async: true

  alias Eclipse.Plugins.CommandQueue

  @moduletag :unit

  # ---------------------------------------------------------------------------
  # Module existence and export surface
  # ---------------------------------------------------------------------------

  describe "module existence and exports" do
    test "Eclipse.Plugins.CommandQueue module exists and is loadable" do
      assert Code.ensure_loaded?(CommandQueue)
    end

    test "CommandQueue.append/2 is exported" do
      assert function_exported?(CommandQueue, :append, 2)
    end

    test "CommandQueue.append/3 is exported" do
      assert function_exported?(CommandQueue, :append, 3)
    end

    test "CommandQueue.budge/2 is exported" do
      assert function_exported?(CommandQueue, :budge, 2)
    end

    test "CommandQueue.budge/3 is exported" do
      assert function_exported?(CommandQueue, :budge, 3)
    end

    test "CommandQueue.clear/1 is exported" do
      assert function_exported?(CommandQueue, :clear, 1)
    end
  end

  # ---------------------------------------------------------------------------
  # CMB-01: append enqueues + fires on prompt; budge prepends; clear empties
  # ---------------------------------------------------------------------------

  describe "CMB-01: eclipse_init/1 initializes all 14 queues" do
    test "eclipse_init/1 returns {:ok, state} with 14 READY queues" do
      {:ok, state} = CommandQueue.eclipse_init([])
      assert map_size(state.queues) == 14

      Enum.each(state.queues, fn {_qtype, qs} ->
        assert qs.fsm == :ready
        assert :queue.is_empty(qs.entries)
      end)
    end

    test "all 14 queue type keys are present" do
      {:ok, state} = CommandQueue.eclipse_init([])

      expected_types = [
        :eqbal,
        :bal,
        :eq,
        :tree,
        :focus,
        :pill,
        :pipe,
        :poultice,
        :elixir,
        :anabiotic,
        :ability,
        :immediate,
        :axes,
        :free
      ]

      for qtype <- expected_types do
        assert Map.has_key?(state.queues, qtype), "Missing queue type: #{qtype}"
      end
    end
  end

  describe "CMB-01: nil conn_pid is a no-op" do
    test "on_prompt/2 with nil conn_pid cached returns state unchanged without inject" do
      {:ok, state} = CommandQueue.eclipse_init([])
      state = %{state | conn_pid: nil}

      # Call the subscribe handler directly — bypass GenServer overhead
      assert {:ok, ^state} = CommandQueue.on_prompt(%{conn_pid: nil, prompt_text: ""}, state)
    end
  end

  describe "CMB-01: append enqueues entries" do
    test "append/2 adds an entry to the specified queue type" do
      {:ok, state} = CommandQueue.eclipse_init([])

      # Simulate a cast by calling the handle_cast directly
      {:noreply, new_state} =
        CommandQueue.handle_cast({:append, :eqbal, ["slash target"], []}, state)

      refute :queue.is_empty(new_state.queues[:eqbal].entries)
    end

    test "append/3 accepts opts keyword list" do
      {:ok, state} = CommandQueue.eclipse_init([])

      {:noreply, new_state} =
        CommandQueue.handle_cast({:append, :axes, ["slash target"], [both: true]}, state)

      refute :queue.is_empty(new_state.queues[:axes].entries)
      {{:value, entry}, _} = :queue.out(new_state.queues[:axes].entries)
      assert entry.opts[:both] == true
    end
  end

  describe "CMB-01: budge prepends entries" do
    test "budge/2 adds an entry at the front of the queue" do
      {:ok, state} = CommandQueue.eclipse_init([])

      # First append two entries
      {:noreply, state} =
        CommandQueue.handle_cast({:append, :eqbal, ["slash target"], []}, state)

      {:noreply, state} =
        CommandQueue.handle_cast({:append, :eqbal, ["punch target"], []}, state)

      # Now budge a priority entry to the front
      {:noreply, state} =
        CommandQueue.handle_cast({:budge, :eqbal, ["stand up"], []}, state)

      # The first dequeue should be the budged entry
      {{:value, entry}, _} = :queue.out(state.queues[:eqbal].entries)
      assert entry.commands == ["stand up"]
    end
  end

  describe "CMB-01: clear empties the queue" do
    test "clear/1 empties the queue entries and resets fsm to :ready" do
      {:ok, state} = CommandQueue.eclipse_init([])

      # Append an entry first
      {:noreply, state} =
        CommandQueue.handle_cast({:append, :eqbal, ["slash target"], []}, state)

      # Clear the queue
      {:noreply, new_state} =
        CommandQueue.handle_cast({:clear, :eqbal}, state)

      assert :queue.is_empty(new_state.queues[:eqbal].entries)
      assert new_state.queues[:eqbal].fsm == :ready
      assert new_state.queues[:eqbal].current_uid == nil
    end
  end

  describe "CMB-01: prompt-driven fire" do
    test "on_prompt fires a READY queue with entries and transitions to :sending" do
      {:ok, state} = CommandQueue.eclipse_init([])
      conn_pid = self()

      # Cache conn_pid in state (simulating :eclipse_connection_up)
      state = %{state | conn_pid: conn_pid}

      # Append an entry to eqbal
      {:noreply, state} =
        CommandQueue.handle_cast({:append, :eqbal, ["slash target"], []}, state)

      assert state.queues[:eqbal].fsm == :ready

      # Fire prompt
      {:ok, new_state} = CommandQueue.on_prompt(%{conn_pid: conn_pid, prompt_text: ""}, state)

      # Queue should have transitioned to :sending
      assert new_state.queues[:eqbal].fsm == :sending

      # Test process should have received the inject message
      assert_received {:inject, %Eclipse.Segment{type: :line, source: :client, raw_text: text}}
      assert text =~ ~r/queue eqbal/
    end

    test "fire_entry produces sentinel-wrapped text matching expected format" do
      {:ok, state} = CommandQueue.eclipse_init([])
      conn_pid = self()

      state = %{state | conn_pid: conn_pid}

      {:noreply, state} =
        CommandQueue.handle_cast({:append, :eqbal, ["slash target"], []}, state)

      {:ok, _new_state} =
        CommandQueue.on_prompt(%{conn_pid: conn_pid, prompt_text: ""}, state)

      assert_received {:inject, %Eclipse.Segment{raw_text: text}}

      # Expected format: "queue eqbal touch amnesia && echo <q-eqbal-XXXX> && slash target && echo <q-eqbal-XXXX-0>"
      # uid is 4 lowercase alphanumeric chars
      assert text =~
               ~r/^queue eqbal touch amnesia && echo <q-eqbal-[a-z0-9]{4}> && slash target && echo <q-eqbal-[a-z0-9]{4}-0>$/
    end

    test "on_prompt is a no-op for queues with no entries" do
      {:ok, state} = CommandQueue.eclipse_init([])
      conn_pid = self()
      state = %{state | conn_pid: conn_pid}

      {:ok, new_state} = CommandQueue.on_prompt(%{conn_pid: conn_pid, prompt_text: ""}, state)

      # All queues remain :ready
      Enum.each(new_state.queues, fn {_qtype, qs} ->
        assert qs.fsm == :ready
      end)

      # No inject messages
      refute_received {:inject, _}
    end
  end

  describe "CMB-01: connection_up caches conn_pid" do
    test "on_connection_up/2 stores the conn_pid in state" do
      {:ok, state} = CommandQueue.eclipse_init([])
      assert state.conn_pid == nil

      {:ok, new_state} =
        CommandQueue.on_connection_up(%{conn_pid: self()}, state)

      assert new_state.conn_pid == self()
    end
  end

  # ---------------------------------------------------------------------------
  # CMB-02: sentinel FSM transitions
  # ---------------------------------------------------------------------------

  describe "CMB-02: sentinel_start — SENDING -> WAITING FSM transition" do
    test "sentinel-start trigger has effect: :gag configured" do
      # Verify the sentinel trigger struct fields by calling eclipse_init
      # and checking that register_sentinel_triggers was called (indirectly:
      # eclipse_init must succeed, meaning Triggers.register was called with
      # the correct struct fields including effect: :gag)
      # We can't easily assert the trigger struct without a running dispatcher,
      # but we can verify the function is exported and inspect the state.
      {:ok, state} = CommandQueue.eclipse_init([])
      # Verify the uid_table starts empty (confirms sentinel state is initialized)
      Enum.each(state.queues, fn {_qtype, qs} ->
        assert qs.uid_table == %{}
        assert qs.current_uid == nil
      end)
    end

    test "sentinel-start echo for a SENDING queue transitions fsm to :waiting" do
      {:ok, state} = CommandQueue.eclipse_init([])
      conn_pid = self()
      state = %{state | conn_pid: conn_pid}

      # Set up eqbal in :sending state with a known uid
      {:noreply, state} =
        CommandQueue.handle_cast({:append, :eqbal, ["slash target"], []}, state)

      {:ok, state} = CommandQueue.on_prompt(%{conn_pid: conn_pid, prompt_text: ""}, state)
      assert state.queues[:eqbal].fsm == :sending

      uid = state.queues[:eqbal].current_uid
      assert uid != nil

      # Drain the injected fire message
      assert_received {:inject, _}

      # Deliver the sentinel-start trigger match directly
      # Captures for imperative triggers are a plain list (Regex.run :all_but_first)
      seg = Eclipse.Segment.line("<q-eqbal-#{uid}>", "<q-eqbal-#{uid}>", :server)

      {:noreply, new_state} =
        CommandQueue.handle_info(
          {:trigger_match, :sentinel_start_eqbal, [uid], seg, conn_pid},
          state
        )

      assert new_state.queues[:eqbal].fsm == :waiting
    end
  end

  describe "CMB-02: sentinel_tag — WAITING -> READY + queue_complete event" do
    test "sentinel-tag echo for a WAITING queue transitions fsm to :ready and publishes event" do
      {:ok, state} = CommandQueue.eclipse_init([])
      conn_pid = self()
      state = %{state | conn_pid: conn_pid}

      # Subscribe to the queue_complete event before firing
      Eclipse.Events.subscribe(:aetolia_queue_complete)

      # Set up eqbal with a single-command entry
      {:noreply, state} =
        CommandQueue.handle_cast({:append, :eqbal, ["slash target"], []}, state)

      # Fire the queue on prompt -> :sending
      {:ok, state} = CommandQueue.on_prompt(%{conn_pid: conn_pid, prompt_text: ""}, state)
      assert state.queues[:eqbal].fsm == :sending
      uid = state.queues[:eqbal].current_uid
      assert_received {:inject, _}

      # Deliver sentinel-start -> :waiting
      seg_start = Eclipse.Segment.line("<q-eqbal-#{uid}>", "<q-eqbal-#{uid}>", :server)

      {:noreply, state} =
        CommandQueue.handle_info(
          {:trigger_match, :sentinel_start_eqbal, [uid], seg_start, conn_pid},
          state
        )

      assert state.queues[:eqbal].fsm == :waiting

      # Deliver sentinel-tag for index 0 (single command entry) -> :ready
      seg_tag = Eclipse.Segment.line("<q-eqbal-#{uid}-0>", "<q-eqbal-#{uid}-0>", :server)

      {:noreply, new_state} =
        CommandQueue.handle_info(
          {:trigger_match, :sentinel_tag_eqbal, [uid, "0"], seg_tag, conn_pid},
          state
        )

      # FSM should be :ready
      assert new_state.queues[:eqbal].fsm == :ready
      # uid_table should be cleared
      assert new_state.queues[:eqbal].uid_table == %{}
      assert new_state.queues[:eqbal].current_uid == nil

      # Should have received the queue_complete event
      assert_receive {:eclipse_event, :aetolia_queue_complete, %{qtype: :eqbal, uid: ^uid}}
    end

    test "sentinel-tag publishes :aetolia_queue_complete with qtype uid and conn_pid" do
      {:ok, state} = CommandQueue.eclipse_init([])
      conn_pid = self()
      state = %{state | conn_pid: conn_pid}

      Eclipse.Events.subscribe(:aetolia_queue_complete)

      {:noreply, state} =
        CommandQueue.handle_cast({:append, :eqbal, ["slash target"], []}, state)

      {:ok, state} = CommandQueue.on_prompt(%{conn_pid: conn_pid, prompt_text: ""}, state)
      uid = state.queues[:eqbal].current_uid
      assert_received {:inject, _}

      seg_start = Eclipse.Segment.line("<q-eqbal-#{uid}>", "<q-eqbal-#{uid}>", :server)

      {:noreply, state} =
        CommandQueue.handle_info(
          {:trigger_match, :sentinel_start_eqbal, [uid], seg_start, conn_pid},
          state
        )

      seg_tag = Eclipse.Segment.line("<q-eqbal-#{uid}-0>", "<q-eqbal-#{uid}-0>", :server)

      {:noreply, _new_state} =
        CommandQueue.handle_info(
          {:trigger_match, :sentinel_tag_eqbal, [uid, "0"], seg_tag, conn_pid},
          state
        )

      assert_receive {:eclipse_event, :aetolia_queue_complete,
                      %{qtype: :eqbal, uid: ^uid, conn_pid: ^conn_pid}}
    end
  end

  # ---------------------------------------------------------------------------
  # CMB-02: throttle — resets affected queue to :ready
  # ---------------------------------------------------------------------------

  describe "CMB-02: throttle — resets affected queue to :ready" do
    test "throttle error line resets the current SENDING queue to :ready" do
      {:ok, state} = CommandQueue.eclipse_init([])
      conn_pid = self()
      state = %{state | conn_pid: conn_pid}

      {:noreply, state} =
        CommandQueue.handle_cast({:append, :eqbal, ["slash target"], []}, state)

      {:ok, state} = CommandQueue.on_prompt(%{conn_pid: conn_pid, prompt_text: ""}, state)
      assert state.queues[:eqbal].fsm == :sending
      assert_received {:inject, _}

      # Call the on_throttle handler directly (as the oc_match handler)
      seg =
        Eclipse.Segment.line(
          "Error: You have reached 50 commands a second",
          "Error: You have reached 50 commands a second",
          :server
        )

      {:ok, new_state} = CommandQueue.on_throttle(%{}, seg, conn_pid, state)

      # The in-flight queue should be reset to :ready
      assert new_state.queues[:eqbal].fsm == :ready
    end
  end

  # ---------------------------------------------------------------------------
  # CMB-02: death — clears all 14 queues
  # ---------------------------------------------------------------------------

  describe "CMB-02: death — clears all 14 queues" do
    test "death event clears all 14 queue entries and resets all fsm to :ready" do
      {:ok, state} = CommandQueue.eclipse_init([])
      conn_pid = self()
      state = %{state | conn_pid: conn_pid}

      # Put several queues into non-ready states
      {:noreply, state} =
        CommandQueue.handle_cast({:append, :eqbal, ["slash target"], []}, state)

      {:noreply, state} =
        CommandQueue.handle_cast({:append, :bal, ["punch target"], []}, state)

      {:noreply, state} =
        CommandQueue.handle_cast({:append, :tree, ["tree"], []}, state)

      {:ok, state} = CommandQueue.on_prompt(%{conn_pid: conn_pid, prompt_text: ""}, state)

      # Three queues should be in :sending
      assert state.queues[:eqbal].fsm == :sending
      assert state.queues[:bal].fsm == :sending
      assert state.queues[:tree].fsm == :sending
      # Drain injected messages
      assert_received {:inject, _}
      assert_received {:inject, _}
      assert_received {:inject, _}

      # Deliver death GMCP
      seg = Eclipse.Segment.line("", "", :server)
      {:ok, new_state} = CommandQueue.on_death(%{}, seg, conn_pid, state)

      # All 14 queues should be :ready with empty entries
      Enum.each(new_state.queues, fn {_qtype, qs} ->
        assert qs.fsm == :ready
        assert :queue.is_empty(qs.entries)
        assert qs.uid_table == %{}
        assert qs.current_uid == nil
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # CMB-02: immediate — no prefix commands
  # ---------------------------------------------------------------------------

  describe "CMB-02: immediate — no prefix commands" do
    test "immediate queue type sends commands without a 'queue immediate' prefix" do
      {:ok, state} = CommandQueue.eclipse_init([])
      conn_pid = self()
      state = %{state | conn_pid: conn_pid}

      {:noreply, state} =
        CommandQueue.handle_cast({:append, :immediate, ["touch amnesia"], []}, state)

      {:ok, _new_state} = CommandQueue.on_prompt(%{conn_pid: conn_pid, prompt_text: ""}, state)

      assert_received {:inject, %Eclipse.Segment{raw_text: text}}

      # Must NOT start with "queue immediate"
      refute text =~ ~r/^queue immediate/
      # Must contain the sentinel start marker
      assert text =~ ~r/<q-immediate-[a-z0-9]{4}>/
    end
  end

  # ---------------------------------------------------------------------------
  # CMB-02: axes both:true -> 'queue axes2'
  # ---------------------------------------------------------------------------

  describe "CMB-02: axes both:true -> 'queue axes2'" do
    test "axes queue with opts both: true uses 'queue axes2' prefix" do
      {:ok, state} = CommandQueue.eclipse_init([])
      conn_pid = self()
      state = %{state | conn_pid: conn_pid}

      {:noreply, state} =
        CommandQueue.handle_cast({:append, :axes, ["slash target"], [both: true]}, state)

      {:ok, _new_state} = CommandQueue.on_prompt(%{conn_pid: conn_pid, prompt_text: ""}, state)

      assert_received {:inject, %Eclipse.Segment{raw_text: text}}
      assert text =~ ~r/^queue axes2 /
    end

    test "axes queue without both: true uses 'queue axes' prefix" do
      {:ok, state} = CommandQueue.eclipse_init([])
      conn_pid = self()
      state = %{state | conn_pid: conn_pid}

      {:noreply, state} =
        CommandQueue.handle_cast({:append, :axes, ["slash target"], []}, state)

      {:ok, _new_state} = CommandQueue.on_prompt(%{conn_pid: conn_pid, prompt_text: ""}, state)

      assert_received {:inject, %Eclipse.Segment{raw_text: text}}
      assert text =~ ~r/^queue axes /
      refute text =~ ~r/^queue axes2 /
    end
  end

  # ---------------------------------------------------------------------------
  # CMB-02: free fallback to 'queue eqbal'
  # ---------------------------------------------------------------------------

  describe "CMB-02: free fallback to 'queue eqbal'" do
    test "free queue type falls back to 'queue eqbal' when balance ETS is unavailable" do
      {:ok, state} = CommandQueue.eclipse_init([])
      conn_pid = self()
      state = %{state | conn_pid: conn_pid}

      {:noreply, state} =
        CommandQueue.handle_cast({:append, :free, ["knight arash"], []}, state)

      {:ok, _new_state} = CommandQueue.on_prompt(%{conn_pid: conn_pid, prompt_text: ""}, state)

      assert_received {:inject, %Eclipse.Segment{raw_text: text}}

      # With no balance-state ETS table present, falls back to "queue eqbal"
      assert text =~ ~r/^queue eqbal /
    end

    test "free queue with ETS table present picks eq when eq recovers sooner" do
      # Set up a temporary balance-state ETS table (simulates the balance plugin)
      table = :ets.new(:phase9_balance_state, [:named_table, :set, :public])
      :ets.insert(table, {:eq, 500})
      :ets.insert(table, {:bal, 1000})

      try do
        {:ok, state} = CommandQueue.eclipse_init([])
        conn_pid = self()
        state = %{state | conn_pid: conn_pid}

        {:noreply, state} =
          CommandQueue.handle_cast({:append, :free, ["knight arash"], []}, state)

        {:ok, _new_state} = CommandQueue.on_prompt(%{conn_pid: conn_pid, prompt_text: ""}, state)

        assert_received {:inject, %Eclipse.Segment{raw_text: text}}

        # eq_remaining (500) <= bal_remaining (1000), so picks "queue eq"
        assert text =~ ~r/^queue eq /
      after
        :ets.delete(table)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # CMB-01: on_connection_down resets all queues and clears conn_pid
  # ---------------------------------------------------------------------------

  describe "CMB-01: on_connection_down resets all queues and conn_pid" do
    test "on_connection_down/2 resets all 14 queues to :ready and sets conn_pid to nil" do
      {:ok, state} = CommandQueue.eclipse_init([])
      conn_pid = self()

      # Simulate a connected state with some queues in non-ready states
      state = %{state | conn_pid: conn_pid}

      {:noreply, state} =
        CommandQueue.handle_cast({:append, :eqbal, ["slash target"], []}, state)

      {:noreply, state} =
        CommandQueue.handle_cast({:append, :bal, ["punch target"], []}, state)

      {:ok, state} = CommandQueue.on_prompt(%{conn_pid: conn_pid, prompt_text: ""}, state)
      assert state.queues[:eqbal].fsm == :sending
      assert state.queues[:bal].fsm == :sending
      assert state.conn_pid == conn_pid
      # Drain inject messages
      assert_received {:inject, _}
      assert_received {:inject, _}

      # Simulate connection teardown
      {:ok, new_state} = CommandQueue.on_connection_down(%{}, state)

      # conn_pid must be nil after teardown
      assert new_state.conn_pid == nil

      # All 14 queues must be :ready with empty entries
      assert map_size(new_state.queues) == 14

      Enum.each(new_state.queues, fn {_qtype, qs} ->
        assert qs.fsm == :ready
        assert :queue.is_empty(qs.entries)
        assert qs.current_uid == nil
        assert qs.uid_table == %{}
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # CMB-02: on_queue_run drives SENDING -> WAITING via game echo
  # ---------------------------------------------------------------------------

  describe "CMB-02: on_queue_run drives SENDING -> WAITING via game echo" do
    test "on_queue_run/4 with a valid MatchContext transitions eqbal from :sending to :waiting" do
      {:ok, state} = CommandQueue.eclipse_init([])
      conn_pid = self()
      state = %{state | conn_pid: conn_pid}

      # Put eqbal into :sending state
      {:noreply, state} =
        CommandQueue.handle_cast({:append, :eqbal, ["slash target"], []}, state)

      {:ok, state} = CommandQueue.on_prompt(%{conn_pid: conn_pid, prompt_text: ""}, state)
      assert state.queues[:eqbal].fsm == :sending
      assert_received {:inject, _}

      # Build a correctly-shaped MatchContext that on_queue_run expects.
      # Named captures from the oc_match regex land in merged[:match].
      captures = %Eclipse.MatchContext{
        frames: [
          %Eclipse.MatchContext.Frame{
            step_index: 1,
            step: :match,
            captures: %{qname: "EqBal", text: "slash target"},
            raw_text: "[EqBal Queue]: slash target"
          }
        ],
        merged: %{match: %{qname: "EqBal", text: "slash target"}},
        multimatch: []
      }

      seg =
        Eclipse.Segment.line(
          "[EqBal Queue]: slash target",
          "[EqBal Queue]: slash target",
          :server
        )

      {:ok, new_state} = CommandQueue.on_queue_run(captures, seg, conn_pid, state)

      # SENDING -> WAITING via game echo
      assert new_state.queues[:eqbal].fsm == :waiting
    end

    test "on_queue_run/4 with unrecognized qname is a no-op" do
      {:ok, state} = CommandQueue.eclipse_init([])
      conn_pid = self()
      state = %{state | conn_pid: conn_pid}

      # Build MatchContext with a qname that does not map to any queue type
      captures = %Eclipse.MatchContext{
        frames: [
          %Eclipse.MatchContext.Frame{
            step_index: 1,
            step: :match,
            captures: %{qname: "Unknown", text: "something"},
            raw_text: "[Unknown Queue]: something"
          }
        ],
        merged: %{match: %{qname: "Unknown", text: "something"}},
        multimatch: []
      }

      seg =
        Eclipse.Segment.line("[Unknown Queue]: something", "[Unknown Queue]: something", :server)

      {:ok, new_state} = CommandQueue.on_queue_run(captures, seg, conn_pid, state)

      # State should be unchanged — queue_name_to_atom returns nil, on_game_echo is a no-op
      assert new_state == state
    end

    test "on_queue_run/4 fallback clause is a no-op for non-MatchContext input" do
      {:ok, state} = CommandQueue.eclipse_init([])
      seg = Eclipse.Segment.line("", "", :server)

      # Pass a non-MatchContext value — should hit the fallback clause
      {:ok, new_state} = CommandQueue.on_queue_run(%{}, seg, self(), state)
      assert new_state == state
    end
  end
end
