defmodule Eclipse.Plugin.D17CompetitionCheckTest do
  @moduledoc """
  Phase 6.3 HUMAN-UAT #2 / REVIEW WR-01 verification — proves D-17 author-clause-first
  precedence under TRUE competition (same `{chain_id, reason}` on both the
  hand-written `handle_info` clause AND the macro-injected one).

  The pre-existing `OcD17BackwardCompat` test uses different chain_ids
  (`:my_chain` literal vs derived `:on_my_chain`), so the clauses never compete
  — it only proves the no-collision path. This test forces collision by passing
  `id: :my_chain` to `oc_match`, making both clauses pattern-match the same
  `{:chain_cancelled, :my_chain, :cancel_on}` message.

  Delete this file after the WR-01 verdict is recorded in 06.3-HUMAN-UAT.md.
  """
  use ExUnit.Case, async: false

  test "hand-written handle_info wins when chain_id matches macro-emitted clause" do
    Code.eval_string("""
    defmodule Eclipse.TestPlugin.D17TrueCompetition do
      use Eclipse.Plugin, name: :d17_true_competition, deps: []

      @impl GenServer
      def handle_info({:chain_cancelled, :my_chain, :cancel_on}, state) do
        if t = state[:target], do: send(t, :hand_written_matched)
        {:noreply, state}
      end

      oc_on_cancelled do
        :cancel_on ->
          if t = state[:target], do: send(t, :macro_injected_matched)
          state
      end

      oc_match {:line, ~r/^a$/, id: :my_chain, reset_on_prompt: false, idle_timeout: 60_000}
      oc_then {:line, ~r/^b$/}
      def on_chain(_, _, _, state), do: {:ok, state}

      @impl Eclipse.Plugin
      def eclipse_init(opts) do
        {:ok, %{__eclipse__: %{name: :d17_true_competition, deps: []},
                target: Keyword.get(opts, :target)}}
      end
    end
    """)

    {:ok, pid} = GenServer.start_link(Eclipse.TestPlugin.D17TrueCompetition, target: self())

    try do
      send(pid, {:chain_cancelled, :my_chain, :cancel_on})
      assert_receive :hand_written_matched, 100
      refute_receive :macro_injected_matched, 50
      assert Process.alive?(pid)
    after
      GenServer.stop(pid)
      :code.purge(Eclipse.TestPlugin.D17TrueCompetition)
      :code.delete(Eclipse.TestPlugin.D17TrueCompetition)
    end
  end
end
