# credo:disable-for-this-file Credo.Check.Warning.WrongTestFilename
# Filename intentionally `chain_latency_bench.exs` (not `_test.exs`) — runs as
# benchmark via @moduletag :benchmark, opt-in only with `mix test --include benchmark`.
defmodule Eclipse.ChainLatencyBench do
  @moduledoc """
  Phase 05.2 latency benchmark for **Req. 11** — enforces the in-path chain
  p95/p99 wall-clock budget on commodity CI hardware.

  Two scenarios:
  - 0 registered triggers, 10K events → p95 ≤ 1ms
  - 100 registered triggers, 10K events → p95 ≤ 5ms and p99 ≤ 10ms

  Tagged `@moduletag :benchmark` so it is excluded by default
  (`ExUnit.start(exclude: [:benchmark])`); CI runs with
  `mix test --include benchmark --cover` per `.github/workflows/ci.yml`.

  ## REVIEW REVISION (Plan 05 Concern #2 — latency budget contingency PRE-APPLIED)

  The 100-trigger setup distributes triggers across `:line` (50) + `:gmcp` (50)
  so each line segment's per-event scan walks exactly ONE bucket of 50 rows
  (in `:eclipse_triggers_line`) — not 100 in a combined table. The
  source-bucketed ETS layout (Plan 05 REVIEW REVISION) is the architectural
  choice that protects the p95 ≤ 5ms threshold.

  Skeleton + threshold values verbatim from
  `.planning/phases/05.2-middleware-and-trigger-registry/05.2-RESEARCH.md`
  lines 1166-1218.
  """
  use ExUnit.Case, async: false
  @moduletag :benchmark
  @moduletag timeout: 60_000

  alias Eclipse.Middleware.{Chain, TriggerDispatcher}

  @event_count 10_000

  setup_all do
    # Application supervision tree starts TriggerDispatcher in :test env. Wait
    # for the dispatcher's handle_continue(:create_tables, _) to have run so
    # the three source-bucket ETS tables exist.
    :ok = ensure_tables_ready()
    :ok
  end

  setup do
    clear_triggers()

    # Reset dispatcher monitors + owners_index so prior tests' :DOWN cleanup
    # paths don't bleed.
    if Process.whereis(TriggerDispatcher) do
      :sys.replace_state(TriggerDispatcher, fn s ->
        Map.merge(s, %{monitors: %{}, owners_index: %{}})
      end)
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

  defp percentile(sorted, p) when p > 0 and p <= 1 do
    idx = max(0, trunc(p * length(sorted)) - 1)
    Enum.at(sorted, idx)
  end

  # Hand-rolled per-segment wall-clock measurement using
  # :erlang.monotonic_time(:nanosecond). VERIFIED in RESEARCH.md line 1220:
  # OTP 27 supports :nanosecond unit; macOS-precision quirk fixed in OTP 22.2.
  defp drive_one(chain, seg) do
    t0 = :erlang.monotonic_time(:nanosecond)
    _ = Chain.run(chain, seg)
    :erlang.monotonic_time(:nanosecond) - t0
  end

  # Plan 04A (D-04): TriggerDispatcher reads via
  # Eclipse.Triggers.all_for_source/2 which auto-selects the direction-tagged
  # source-bucketed ETS table. The table arg passed in the chain stage is
  # informational — we use `:eclipse_triggers_server_line` as the canonical
  # "primary" bucket atom to match the dispatcher's __eclipse_table__/0 override.
  defp dispatcher_chain do
    [{TriggerDispatcher, :eclipse_triggers_server_line}]
  end

  # REVIEW REVISION (Plan 05): clear all three source-bucketed tables.
  defp clear_triggers do
    Enum.each(Eclipse.Triggers.list(), fn t ->
      Eclipse.Triggers.unregister(t.id, t.owner)
    end)
  end

  # REVIEW REVISION (Plan 05 Concern #2 contingency PRE-APPLIED): split N
  # triggers across :line and :gmcp source buckets. With n=100, each line
  # segment scans only 50 rows in :eclipse_triggers_line, NOT 100 rows in a
  # combined table. This is the latency-budget protection both reviewers
  # asked for.
  defp register_n_triggers(n) do
    clear_triggers()

    line_count = div(n, 2)
    gmcp_count = n - line_count

    Enum.each(1..line_count, fn i ->
      {:ok, _} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :"line_#{i}",
          source: :line,
          pattern: Regex.compile!("benchpat#{i} (\\d+)"),
          effect: :none,
          notify: nil,
          owner: self()
        })
    end)

    Enum.each(1..gmcp_count, fn i ->
      {:ok, _} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :"gmcp_#{i}",
          source: :gmcp,
          pattern: "Bench.Pkg" <> Integer.to_string(i),
          effect: :none,
          notify: nil,
          owner: self()
        })
    end)
  end

  test "Plan 04A — register_n_triggers/1 lands rows in direction-tagged source-bucketed tables (latency budget protection)" do
    register_n_triggers(100)
    assert :ets.tab2list(:eclipse_triggers_server_line) |> length() == 50
    assert :ets.tab2list(:eclipse_triggers_server_gmcp) |> length() == 50
    assert :ets.tab2list(:eclipse_triggers_server_prompt) == []
    clear_triggers()
  end

  test "Req. 11 — p95 ≤ 1ms with 0 triggers over 10K events" do
    clear_triggers()
    :erlang.garbage_collect()

    chain = dispatcher_chain()
    seg = Eclipse.Segment.line("ordinary mud line", "ordinary mud line")

    samples = for _ <- 1..@event_count, do: drive_one(chain, seg)
    sorted = Enum.sort(samples)
    p50_ns = percentile(sorted, 0.50)
    p95_ns = percentile(sorted, 0.95)
    p99_ns = percentile(sorted, 0.99)
    p95_ms = p95_ns / 1_000_000

    if System.get_env("BENCH_PRINT") == "1" do
      IO.puts(
        "[bench] 0 triggers — p50=#{Float.round(p50_ns / 1_000_000, 4)}ms " <>
          "p95=#{Float.round(p95_ms, 4)}ms " <>
          "p99=#{Float.round(p99_ns / 1_000_000, 4)}ms"
      )
    end

    assert p95_ms <= 1.0, "p95 was #{p95_ms}ms with 0 triggers (threshold: 1.0ms)"
  end

  test "Req. 11 — p95 ≤ 5ms and p99 ≤ 10ms with 100 triggers over 10K events (REVIEW REVISION — source-bucketed ETS)" do
    register_n_triggers(100)
    :erlang.garbage_collect()

    chain = dispatcher_chain()
    seg = Eclipse.Segment.line("ordinary mud line", "ordinary mud line")

    samples = for _ <- 1..@event_count, do: drive_one(chain, seg)
    sorted = Enum.sort(samples)
    p50_ns = percentile(sorted, 0.50)
    p95_ns = percentile(sorted, 0.95)
    p99_ns = percentile(sorted, 0.99)

    p95_ms = p95_ns / 1_000_000
    p99_ms = p99_ns / 1_000_000

    if System.get_env("BENCH_PRINT") == "1" do
      IO.puts(
        "[bench] 100 triggers (50 line + 50 gmcp) — p50=#{Float.round(p50_ns / 1_000_000, 4)}ms " <>
          "p95=#{Float.round(p95_ms, 4)}ms " <>
          "p99=#{Float.round(p99_ms, 4)}ms"
      )
    end

    # REVIEW REVISION: with the source-bucketed layout the line segment only
    # walks 50 rows (in :eclipse_triggers_line), not 100 in a combined table.
    # This is the Concern #2 contingency pre-applied in Plan 05.
    assert p95_ms <= 5.0,
           "p95 was #{p95_ms}ms with 100 triggers (50 line + 50 gmcp); threshold: 5.0ms"

    assert p99_ms <= 10.0,
           "p99 was #{p99_ms}ms with 100 triggers (50 line + 50 gmcp); threshold: 10.0ms"

    clear_triggers()
  end
end
