defmodule Eclipse.Middleware.Chain do
  @moduledoc """
  Pure-function middleware chain runner (Phase 05.2 — Req. 4 + Req. 6).

  Walks a list of `{module, ets_table}` stages and applies each stage's
  `process/2` to the segment in caller-supplied order. Each call is wrapped
  in `try/rescue/catch` — a raise, throw, or process exit logs `:warning`
  and passes the **original** segment through unchanged to the next stage
  (per CONTEXT.md D-07). The chain runs in the calling
  `Eclipse.ConnectionHandler` process, so a misbehaving stage that bypasses
  `try/rescue` (e.g. via `Process.exit(self(), :normal)`) MUST also be
  caught by `catch kind, reason` or it would terminate the connection.

  ## Gag-flag-not-halt (Req. 6, Pitfall 4)

  Phase 5/5.1 short-circuited on `:gag`. That is GONE in 5.2: `:gag` is a
  flag in `segment.flags`, not a halt signal. Every stage runs regardless
  of flags already set by earlier stages. The chain runner therefore uses
  `Enum.reduce/3` — never the early-halt variant. Stages that need to act
  on `:gag` read `Eclipse.Segment.gagged?/1`; the forward step in
  `ConnectionHandler` skips emitting bytes when the final segment is gagged.

  ## Non-`Segment` returns

  A buggy or malicious stage that returns a non-`%Eclipse.Segment{}` value
  is logged at `:warning` and the **original** segment is passed through
  unchanged (T-05.2-03-02 mitigation). Downstream stages cannot be poisoned
  by upstream contract violations.

  No GenServer state. Called directly from `Eclipse.ConnectionHandler`
  once per segment. Pure module on the critical path — same precedent as
  `Eclipse.TelnetParser`, `Eclipse.LineBuffer`, `Eclipse.GmcpParser`.
  """

  require Logger

  @type stage :: {module(), :ets.tid() | atom() | nil}

  @doc """
  Run the middleware chain. Returns the final segment after every stage has
  had a chance to inspect or transform it. A crashing stage's exception is
  logged and the segment passes through unchanged.

  Per Req. 6: every stage runs regardless of `:gag` (or any other) flag set
  by earlier stages. Use `Eclipse.Segment.gagged?/1` after the chain to
  decide whether to forward the segment's bytes.

  ## Examples

      iex> seg = Eclipse.Segment.line("hi", "hi")
      iex> Eclipse.Middleware.Chain.run([], seg)
      seg
  """
  @spec run([stage()], Eclipse.Segment.t()) :: Eclipse.Segment.t()
  def run(stages, %Eclipse.Segment{} = segment) when is_list(stages) do
    Enum.reduce(stages, segment, fn stage, acc -> run_stage(stage, acc) end)
  end

  # Private: apply one stage with full crash isolation.
  #
  # try/rescue catches Elixir-style exceptions (raise).
  # catch :exit, reason  catches Process.exit/2 + GenServer.call exits.
  # catch :throw, reason catches throw/1.
  # catch kind, reason   is the catch-all for any uncategorised non-error.
  #
  # On any non-Segment return value, log :warning and return the original
  # segment unchanged (T-05.2-03-02). Downstream stages cannot be poisoned.
  #
  # The full {mod, table} stage tuple is carried into the function so log
  # lines can include the table for debugging (a stage that crashes on a
  # specific ETS table is otherwise hard to disambiguate from the module name
  # alone when the same module is reused across tables).
  @spec run_stage(stage(), Eclipse.Segment.t()) :: Eclipse.Segment.t()
  defp run_stage({mod, table} = _stage, %Eclipse.Segment{} = seg) do
    case mod.process(seg, table) do
      %Eclipse.Segment{} = new_seg ->
        new_seg

      other ->
        Logger.warning(
          "Eclipse.Middleware.Chain: #{inspect(mod)} (table=#{inspect(table)}) returned non-Segment #{inspect(other)} on segment #{inspect(seg.type)} — pass-through"
        )

        seg
    end
  rescue
    e ->
      Logger.warning(
        "Eclipse.Middleware.Chain: #{inspect(mod)} (table=#{inspect(table)}) raised #{inspect(e)} on segment #{inspect(seg.type)} — pass-through"
      )

      seg
  catch
    kind, reason ->
      Logger.warning(
        "Eclipse.Middleware.Chain: #{inspect(mod)} (table=#{inspect(table)}) threw #{inspect(kind)}:#{inspect(reason)} on segment #{inspect(seg.type)} — pass-through"
      )

      seg
  end
end
