# Stack Research

**Domain:** Elixir/OTP MUD proxy — v2.0 Developer Tooling additions
**Researched:** 2026-06-10
**Confidence:** HIGH

> This file covers ONLY new dependencies and patterns required for v2.0.
> The full validated v1.0 stack (Ranch, Jason, toml_elixir, FileSystem, Mox, StreamData, etc.)
> is documented in CLAUDE.md and does not need re-research.

---

## Recommended Stack

### New Dependencies (add to mix.exs)

| Technology | Version | Purpose | Why Recommended |
|------------|---------|---------|-----------------|
| `:telemetry` | `~> 1.4` | Event emission for parser throughput, middleware latency, BT tick duration, queue depth | BEAM Telemetry Foundation standard. `telemetry:execute/3` and `telemetry:span/3` are the two call sites you need. Latest is 1.4.2 (May 2026). No transitive deps. |
| `telemetry_metrics` | `~> 1.1` | Metric definitions (counter, summary, last_value) + `ConsoleReporter` for dev/test output | Ships `Telemetry.Metrics.ConsoleReporter` — a supervised GenServer that prints per-event to terminal. Saves writing a hand-rolled reporter for the dev/debug use case. Latest is 1.1.0 (Jan 2025). Depends only on `:telemetry`. |
| `telemetry_poller` | `~> 1.3` | Periodic VM measurements (memory, run queues, process counts) without a hand-rolled poller loop | Emits `[:vm, :memory]`, `[:vm, :total_run_queue_lengths]`, `[:vm, :system_counts]` on a configurable interval. Latest is 1.3.0 (Jul 2025). Purely additive — plugs into the same `:telemetry` handler you already attach. |

### Bundled (no new dep, confirm usage)

| Technology | Source | Purpose | Notes |
|------------|--------|---------|-------|
| `EEx` | Elixir stdlib | Template engine for `mix eclipse.gen.plugin` scaffold | `EEx.eval_string/2` and `Mix.Generator.copy_template/4` (wraps EEx) are all you need. `Mix.Generator` also provides `create_file/3`, `create_directory/2`, `embed_template/2` (macro for inlining EEx at compile time). Zero new deps. |
| `Mix.Generator` | Elixir stdlib (Mix) | File/directory creation in Mix tasks | `embed_template/2` macro inlines a `.eex` template at compile time into a `def <name>_template(assigns)` function. `copy_template/4` evaluates and writes to a destination path. Used by Phoenix generators — the canonical pattern for Mix scaffold tasks. |
| `String.myers_difference/2` | Elixir stdlib | Divergence diffing for session replay | Returns a keyword list of `{:eq, s}`, `{:ins, s}`, `{:del, s}` operations. Sufficient for line-level divergence reports between expected and actual command sequences. No external diff library needed. |
| `:file` / `IO.binwrite/2` | Erlang/Elixir stdlib | Binary session log writes | See log format section below. |
| `System.monotonic_time/1` | Elixir stdlib | Microsecond timestamps in session logs | `System.monotonic_time(:microsecond)` — monotonically increasing, no wall-clock skew. Suitable for replay speed scaling. |

---

## Session Log Format (hand-rolled, no new dep)

**Recommendation: hand-rolled length-prefixed binary framing over `:disk_log`.**

`:disk_log` in internal format adds Erlang term encoding overhead and ties the log format to the BEAM term representation — replay across Elixir versions becomes fragile. In external format it gives you no framing at all. Neither is the right fit.

**Frame layout (per event):**

```
| 1 byte  | 8 bytes        | 4 bytes      | N bytes  |
| source  | timestamp (µs) | length (u32) | payload  |
```

- `source`: `0x01` = server→client, `0x02` = client→server
- `timestamp`: `uint64` big-endian microseconds from `System.monotonic_time(:microsecond)` at session start (delta from epoch avoids absolute time skew)
- `length`: `uint32` big-endian byte count of payload
- `payload`: raw bytes as received off the wire (pre-decompression is fine; post-decompression is better for replay portability — choose one and document it)

Write with `:file.write(fd, frame)` in the `ConnectionHandler` or a dedicated `SessionLogger` GenServer. Read with `:file.read(fd, 13)` for the header, then `:file.read(fd, length)` for the payload — trivial to implement as a `Stream`.

**Why not `:disk_log`:** internal format is Erlang term binary (fragile across versions), external format is unframed (you'd write the same framing anyway), and both add complexity without benefit for a single-file sequential write pattern.

**Why not a third-party binary framing lib:** none exist in the Elixir ecosystem for this use case; the framing above is ~30 lines.

---

## Telemetry Integration Points

The call-site pattern is uniform across all instrumented paths:

```elixir
# Span pattern (parser, middleware chain, BT tick)
:telemetry.span([:eclipse, :telnet_parser, :parse], %{conn: conn_id}, fn ->
  result = do_parse(data)
  {result, %{bytes: byte_size(data)}}
end)

# Execute pattern (queue depth — point-in-time measurement)
:telemetry.execute([:eclipse, :command_queue, :depth], %{depth: n}, %{queue: queue_id})
```

`telemetry_poller` attaches as a child in the application supervisor and needs no call-site changes.

---

## ConsoleReporter vs Hand-rolled Reporter

**Use `Telemetry.Metrics.ConsoleReporter` for dev/test.** It is part of `telemetry_metrics` (already pulled in) and is a supervised GenServer started with `{Telemetry.Metrics.ConsoleReporter, metrics: metrics()}` in the supervision tree — typically under an `only: [:dev]` guard or a config flag. It prints every matching event to `:stdio`.

**Do not** add a hand-rolled logger handler (`:telemetry.attach/4` + `Logger.info`) unless you need structured log output for production. For v2.0 developer tooling, `ConsoleReporter` is exactly the right tool and costs nothing beyond the `telemetry_metrics` dep.

**For production/CI:** leave `telemetry_metrics` in the dep list (no `:only` restriction) but only start `ConsoleReporter` when `config :eclipse, telemetry_console: true`. This avoids console noise in prod without conditional compilation complexity.

---

## mix eclipse.gen.plugin Scaffold

Pattern: a standard Mix task using `Mix.Generator` + embedded EEx templates.

```elixir
defmodule Mix.Tasks.Eclipse.Gen.Plugin do
  use Mix.Task
  import Mix.Generator

  embed_template(:plugin, from_file: "priv/templates/eclipse.gen.plugin/plugin.ex.eex")

  def run([name]) do
    assigns = [mod: Module.concat([Eclipse, Plugins, name]), name: name]
    create_file("lib/eclipse/plugins/#{Macro.underscore(name)}.ex", plugin_template(assigns))
  end
end
```

`embed_template/2` with `from_file:` reads the `.eex` file at compile time and emits a `def plugin_template(assigns)` function — no runtime file dependency. Templates live in `priv/templates/eclipse.gen.plugin/`. This is the Phoenix generator pattern verbatim.

**No external dep needed.** `Mix.Generator` is part of Mix (already a project dependency by definition).

---

## Divergence Detection

`String.myers_difference/2` on stringified command sequences is sufficient for v2.0:

```elixir
expected = Enum.map(expected_cmds, &to_string/1)
actual   = Enum.map(actual_cmds,   &to_string/1)
diff = String.myers_difference(Enum.join(expected, "\n"), Enum.join(actual, "\n"))
```

For structured divergence (matching on GMCP event sequences or BT decisions), compare lists directly and report index of first mismatch — no library needed.

**Do not add exdiff or map_diff.** Both are unmaintained or trivially thin wrappers. The stdlib provides everything needed.

---

## Alternatives Considered

| Category | Recommended | Alternative | Why Not |
|----------|-------------|-------------|---------|
| Telemetry reporter | `Telemetry.Metrics.ConsoleReporter` (bundled with telemetry_metrics) | Hand-rolled `:telemetry.attach` + `Logger.info` | ConsoleReporter is already there once telemetry_metrics is added; hand-rolling is more code for equivalent dev-mode output |
| Telemetry reporter | `Telemetry.Metrics.ConsoleReporter` | `telemetry_metrics_logger` (hex) | Extra dep for a minor formatting preference; ConsoleReporter is sufficient for dev/debug use case |
| Session log format | Hand-rolled binary framing | `:disk_log` internal format | `:disk_log` internal format ties frames to Erlang term encoding; cross-version replay is fragile |
| Session log format | Hand-rolled binary framing | `:disk_log` external format | External format provides no framing; you'd write the same header logic anyway |
| Divergence diffing | `String.myers_difference/2` | `exdiff` hex package | `exdiff` is a thin wrapper around `String.myers_difference/2` with HTML output focus; no benefit for headless test assertions |
| Scaffold templates | `Mix.Generator.embed_template/2` + EEx | `mix_templates` hex package | Extra dep for a pattern Mix already provides natively |
| VM metrics polling | `telemetry_poller` | Hand-rolled `Process.send_after` loop | `telemetry_poller` handles scheduling jitter, supervisor integration, and measurement formatting correctly |

---

## What NOT to Add

| Avoid | Why |
|-------|-----|
| `Phoenix.Telemetry` / `phoenix_live_dashboard` | Web dashboard violates the no-Phoenix constraint; ConsoleReporter covers the dev/debug use case |
| `opentelemetry` / `opentelemetry_exporter` | Full distributed tracing stack for a single-node local proxy is severe overkill; `:telemetry` + `telemetry_metrics` is the right abstraction level |
| `telemetry_metrics_statsd` / `telemetry_metrics_telegraf` | External metric sinks are not a v2.0 requirement; adding them now couples the proxy to external infrastructure |
| `exdiff` | Abandoned/thin wrapper; `String.myers_difference/2` is stdlib |
| `map_diff` | Unmaintained; pattern-match on `Map.equal?/2` + custom walk is sufficient for GMCP state divergence |
| `file_system` for session logs | `file_system` is for watching directories (already used for hot reload). Session logs are write-only sequential streams — no watcher needed. |

---

## mix.exs Changes

```elixir
# Add to deps/0:
{:telemetry, "~> 1.4"},
{:telemetry_metrics, "~> 1.1"},
{:telemetry_poller, "~> 1.3"},
```

All three are runtime deps (no `:only` restriction) — `telemetry` call sites live on the hot path; `telemetry_metrics` and `telemetry_poller` are started in the application supervisor. Gate `ConsoleReporter` start behind a config flag, not a dep restriction.

---

## Version Compatibility

| Package | Version | OTP 27+ | Elixir 1.19+ | Notes |
|---------|---------|---------|--------------|-------|
| `telemetry` | 1.4.2 | Yes | Yes | Erlang NIF-backed handler dispatch; fully compatible |
| `telemetry_metrics` | 1.1.0 | Yes | Yes | Pure Elixir; depends only on `:telemetry` |
| `telemetry_poller` | 1.3.0 | Yes | Yes | Uses `:erlang.memory/0` and `:erlang.statistics/1` — stable OTP APIs |

---

## Sources

- [telemetry on Hex.pm](https://hex.pm/packages/telemetry) — version 1.4.2 confirmed (May 11, 2026)
- [telemetry_metrics on Hex.pm](https://hex.pm/packages/telemetry_metrics) — version 1.1.0 confirmed (Jan 24, 2025)
- [telemetry_poller on Hex.pm](https://hex.pm/packages/telemetry_poller) — version 1.3.0 confirmed (Jul 9, 2025)
- [Telemetry.Metrics.ConsoleReporter docs](https://hexdocs.pm/telemetry_metrics/Telemetry.Metrics.ConsoleReporter.html) — ConsoleReporter API and supervision pattern
- [telemetry v1.4.1 docs](https://hexdocs.pm/telemetry/telemetry.html) — span/3, execute/3, attach/4 API
- [Mix.Generator docs](https://hex.pm/packages/telemetry_metrics) — embed_template/2, copy_template/4, create_file/3 (Elixir Mix stdlib)
- [disk_log Erlang kernel docs](https://www.erlang.org/doc/apps/kernel/disk_log.html) — internal vs external format tradeoffs

---
*Stack research for: Eclipse v2.0 Developer Tooling*
*Researched: 2026-06-10*
