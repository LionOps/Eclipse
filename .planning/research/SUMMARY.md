# Project Research Summary

**Project:** Eclipse v2.0 Developer Tooling
**Domain:** Observability, session capture/replay, debug tooling, and plugin author DX for an Elixir/OTP MUD proxy
**Researched:** 2026-06-10
**Confidence:** HIGH

## Executive Summary

Eclipse v2.0 builds developer tooling on top of a fully-shipped v1.0 proxy core. The research covers five feature areas: session recording & replay with divergence detection (CMB-09..11), `:telemetry` hot-path instrumentation, a live debug tap / session inspector, a GMCP control channel, and plugin author DX (scaffold generator, `@spec` pass, author guide). All features integrate directly with existing v1.0 primitives — `%Segment{}`, `Eclipse.Middleware.Chain.run/2`, `Eclipse.Events` PubSub, `ConnectionHandler.inject/2`, `Eclipse.Plugins.CommandQueue`, and the `Eclipse.Transport` behaviour. No major new infrastructure is required; the milestone is primarily orchestration of existing pieces plus three new supervised GenServers and one new plugin.

The recommended approach treats the hot path as sacrosanct throughout. Every new feature that touches the `ConnectionHandler` segment-dispatch path must use async `send/2` or zero-subscriber PubSub dispatch rather than synchronous calls. The three new dependencies (`:telemetry`, `telemetry_metrics`, `telemetry_poller`) are all stdlib-adjacent, well-maintained, and already standard in the Elixir ecosystem. All other additions (session log framing, divergence diffing, scaffold templates) are hand-rolled on stdlib — no new hex packages needed beyond the telemetry trio.

The primary risks are: (1) the recording path pinning large binaries in memory via BEAM refc sub-binary semantics — mitigated by `:binary.copy/1` at the recorder boundary; (2) replay non-determinism from live system clocks (`System.monotonic_time/0` in `BT.Loop` and `Eclipse.Timers`) — mitigated by an `Eclipse.Clock` abstraction designed before replay is implemented; (3) divergence detection false positives from session-specific GMCP fields (`epoch`, `id`, `token`) — mitigated by a configurable ignore-key list; and (4) passwords captured in the client stream — mitigated by tracking `IAC WILL ECHO` state in the recorder and redacting by default.

## Key Findings

### Recommended Stack

The v1.0 stack is unchanged. Three new runtime dependencies: `:telemetry ~> 1.4` (BEAM Telemetry Foundation standard, NIF-backed handler dispatch), `telemetry_metrics ~> 1.1` (ships `ConsoleReporter` for dev-mode output, depends only on `:telemetry`), and `telemetry_poller ~> 1.3` (periodic VM measurements — memory, run queues, process counts). All three are compatible with OTP 27+ and Elixir 1.19+. Versions confirmed on Hex.pm: telemetry 1.4.2 (May 2026), telemetry_metrics 1.1.0 (Jan 2025), telemetry_poller 1.3.0 (Jul 2025).

All remaining new capabilities use stdlib: `EEx` + `Mix.Generator` for the scaffold generator, `String.myers_difference/2` for divergence diffing, and hand-rolled 13-byte binary framing (source byte + 8-byte timestamp + 4-byte length + payload) for the session log format. `:disk_log` is explicitly rejected — its internal format ties frames to Erlang term encoding, making cross-version replay fragile. No external diff library needed (`exdiff` is unmaintained; `String.myers_difference/2` is sufficient).

**Core new technologies:**
- `:telemetry ~> 1.4`: span/execute emission at hot-path call sites — BEAM standard
- `telemetry_metrics ~> 1.1`: `ConsoleReporter` for dev/debug; gate start behind config flag in prod
- `telemetry_poller ~> 1.3`: VM measurement polling — supervisor child, no call-site changes
- `Mix.Generator` (stdlib): `embed_template/2` + EEx for `mix eclipse.gen.plugin`
- `String.myers_difference/2` (stdlib): divergence diff — no external library needed

### Expected Features

**Must have (table stakes):**
- Session recording: raw `%Segment{}` + monotonic timestamp to binary log — unblocks replay and divergence detection
- Prompt-boundary replay through `Chain.run/2` — what makes it a test harness, not just a log viewer
- Divergence detection: CommandQueue output diff vs golden snapshot — the CMB-11 goal
- `:telemetry` span/execute on parser, middleware chain, BT tick, and CommandQueue depth
- Debug tap: live segment stream via GMCP, default-off, toggled via control channel
- Trigger decision notifications ("why didn't my trigger fire?") when tap is active
- GMCP control channel: `Eclipse.Control.Status`, `Reload`, `ListTriggers`, `TapOn/Off`
- `@spec` pass on all public API surface
- `mix eclipse.gen.plugin` scaffold generator
- Plugin author guide (README + guide doc)

**Should have (differentiators):**
- `Eclipse.Control.BTStatus` — BT loop state without IEx
- `Eclipse.Control.Plugins` — remote plugin enable/disable
- Stats GMCP push (periodic aggregated metrics to Mudlet via `inject/2`)
- Compiled example plugins in `lib/plugins/examples/`

**Defer to v2.x or v3.0:**
- Chain stage trace (requires breaking `Chain.run/2` return contract — validate need against real Aetolia debugging first)
- `mix eclipse.gen.route` scaffold (low value until v3.0 Aetolia route authoring begins)
- Aetolia GMCP event catalog (belongs in v3.0 when state providers are written)
- External metric sinks (`telemetry_metrics_statsd`, Prometheus) — not a v2.0 requirement

### Architecture Approach

All new components integrate without restructuring the existing supervision tree. `ConnectionHandler` gets two small additions: a `capture_sink: pid() | nil` field (async `send/2` after `TelnetParser.feed/2`) and `:eclipse_debug_tap` PubSub publish after each `Chain.run/2`. Two new GenServers join the supervisor: `Eclipse.SessionCapture` (owns file handles) and `Eclipse.Telemetry.Aggregator` (rolling metric windows in ETS). The GMCP control channel is a standard plugin (`Eclipse.Plugins.Control`) following the existing `Ping` pattern. `Eclipse.SessionInspector` starts on-demand only, not in the permanent tree.

The replay seam is the `Eclipse.Transport` behaviour — `Eclipse.ReplayTransport` is a fake transport that reads from recorded event logs. `Eclipse.ReplayDriver` starts a `ConnectionHandler` directly (bypassing Ranch) with the fake transport — zero changes to `ConnectionHandler` logic. The `BT.Loop` prompt-tick architecture is already event-driven, so replay ticks at the same points as live sessions.

**Major new components:**
1. `Eclipse.SessionCapture` (GenServer) — file handle owner; receives async messages from `ConnectionHandler`
2. `Eclipse.ReplayTransport` + `Eclipse.ReplayDriver` — fake transport + replay orchestrator
3. `Eclipse.Plugins.Control` (Plugin) — GMCP control channel (Status/Reload/ListTriggers)
4. `Eclipse.SessionInspector` (GenServer, on-demand) — debug tap subscriber
5. `Eclipse.Telemetry.Aggregator` (GenServer) — attaches to `:telemetry`, rolling windows in ETS
6. `mix eclipse.gen.plugin` (Mix Task) — scaffold generator, compile-time only

**Modified components:** `ConnectionHandler` (capture_sink + tap publish), `BT.Loop` (telemetry span), `CommandQueue` (telemetry execute), `Middleware.Chain` (telemetry execute), `Eclipse.Events` (reserve `:eclipse_debug_tap`), `Eclipse.Application` (supervision tree additions).

### Critical Pitfalls

1. **Synchronous file writes on the hot path** — Never `File.write!` inside `ConnectionHandler`. All disk IO via `SessionCapture` GenServer with async `send/2`. Non-negotiable; must be the design contract from day one (CMB-09).

2. **Sub-binary refc pinning large binaries** — `TelnetParser` emits sub-binaries of the `:zlib.inflate` output. Storing these without copying pins the full zlib buffer. Apply `:binary.copy/1` at every recorder capture boundary. Document in the recorder module `@moduledoc` (CMB-09).

3. **Replay non-determinism from live clocks** — `BT.Loop` uses `System.monotonic_time()` for segment tie-breaking; `Eclipse.Timers` fires real timers. An `Eclipse.Clock` abstraction with swappable backends must be designed before replay is implemented (CMB-10).

4. **Divergence false positives from session-specific GMCP fields** — Aetolia GMCP payloads contain `epoch`, `id`, `timestamp`, `token`. Design the ignore-key list schema before writing the first diff algorithm (CMB-11).

5. **CommandQueue sentinel stall during replay** — `CommandQueue` FSM waits for live server echo acknowledgement. Replay harness must disable sentinel tracking (immediate `ready` transition) or inject synthetic echoes. Without this, replay stalls on first combat command (CMB-10).

6. **Password capture in client stream** — `IAC WILL ECHO` signals password entry. Recorder must track ECHO state and redact client `:line` segments during ECHO-suppressed periods. Must ship with first capture implementation (CMB-09).

7. **Blocking telemetry handlers** — `:telemetry.execute/3` runs handlers synchronously in the calling process. Hot-path handlers must use `:ets.update_counter/3` or `send/2` only — never `GenServer.call`, `File.write!`, or `inspect/1` on large terms. Document the rule in the telemetry module (telemetry phase).

## Implications for Roadmap

The dependency graph and risk profile strongly determine build order. Hot-path hardening ships first to stabilize before any new feature touches the connection path.

### Phase 1: Hot-Path Hardening
**Rationale:** In-place modifications with no new component dependencies. Stabilizes the foundation before anything new touches the hot path. Chunk-wise telnet text scanner, `__eclipse_config__/0` default injection, cross-kind `{owner, id}` collision detection, `process_server_events/2` crash containment, GMCP property tests.
**Delivers:** Property-tested, stable foundation for the rest of v2.0.
**Avoids:** Pitfall 7 (parser regression — binary scanner IAC edge cases).
**Research flag:** Skip — targeted fixes to known issues in existing code.

### Phase 2: Telemetry Instrumentation
**Rationale:** Low-risk (just call-site additions), provides observability that makes all subsequent phases debuggable. Instrument before building new features so every subsequent phase ships with metrics from day one.
**Delivers:** Per-path latency measurements, CommandQueue depth counter, VM metrics, `ConsoleReporter` gated behind config flag.
**Uses:** `:telemetry ~> 1.4`, `telemetry_metrics ~> 1.1`, `telemetry_poller ~> 1.3`.
**Avoids:** Pitfall 5 (blocking telemetry handlers) — benchmark handler cost and document the no-blocking rule in this phase.
**Research flag:** Skip — BEAM telemetry is well-documented; call-site placement fully mapped in ARCHITECTURE.md.

### Phase 3: GMCP Control Channel
**Rationale:** Simplest new component — a single plugin following the existing `Ping` pattern. Provides `TapOn/TapOff` surface before the debug tap is built. No new infrastructure.
**Delivers:** `Eclipse.Plugins.Control` with Status, Reload, ListTriggers. Mudlet keybind can trigger proxy reload without IEx.
**Avoids:** `String.to_atom/1` on GMCP input — use `String.to_existing_atom/1` with allow-list.
**Research flag:** Skip — wires only existing APIs; zero new abstractions.

### Phase 4: Session Capture (CMB-09)
**Rationale:** Required before replay or divergence detection can proceed. The `capture_sink` field, async `send/2` pattern, ECHO-state tracking, and password redaction must all be established together — these cannot be retrofitted.
**Delivers:** `Eclipse.SessionCapture` GenServer, 13-byte binary log format, `ConnectionHandler` `capture_sink` field, ECHO-state tracking + password redaction, `Eclipse.Session.CaptureStart/Stop` GMCP commands.
**Avoids:** Pitfall 1 (sync write latency), Pitfall 2 (refc pinning), Pitfall 8 (password capture). All three must ship together.
**Research flag:** Skip for design — architecture is fully specified. Requires careful implementation review for `:binary.copy/1` contract and ECHO-state tracking.

### Phase 5: Debug Tap / Session Inspector
**Rationale:** Builds on stable hot path (Phase 1) and GMCP control channel (Phase 3). PubSub approach (not middleware) keeps tap off by default with near-zero cost when inactive — zero-subscriber `Registry.dispatch/3` is essentially free.
**Delivers:** `:eclipse_debug_tap` reserved topic, post-`Chain.run` publish in `ConnectionHandler`, `Eclipse.SessionInspector` GenServer (on-demand), trigger decision notifications, `TapOn/TapOff` wired through control channel.
**Avoids:** Pitfall 6 (debug tap mailbox blowup) — bounded subscriber with mailbox-depth gating in initial implementation.
**Research flag:** Skip — PubSub tap with bounded subscriber is well-understood.

### Phase 6: Replay + Divergence Detection (CMB-10, CMB-11)
**Rationale:** Requires Phase 4 (capture files to replay). The `Eclipse.Clock` abstraction for determinism and the CommandQueue sentinel mode decision are significant design choices that should not be conflated with capture implementation.
**Delivers:** `Eclipse.ReplayTransport`, `Eclipse.ReplayDriver`, `Eclipse.ReplayFixture` ExUnit helper, divergence comparison with GMCP ignore-key list, golden snapshot files alongside `.eclipselog` recordings, full CMB-09..11 test coverage.
**Avoids:** Pitfall 3 (replay non-determinism), Pitfall 4 (divergence false positives), Pitfall 9 (CommandQueue sentinel stall). These three are the core complexity of this phase.
**Research flag:** Needs `--research-phase`. `Eclipse.Clock` abstraction shape and CommandQueue sentinel decision both need explicit design with trade-off documentation before planning this phase.

### Phase 7: Plugin Author DX
**Rationale:** Independent of all runtime features. Can proceed in parallel with Phases 4-6. `@spec` pass and guide should trail telemetry phase so all event names are known before they are documented.
**Delivers:** `mix eclipse.gen.plugin` scaffold task, `@spec` pass on all public surface, plugin author guide + README, compiled example plugins.
**Avoids:** Scaffold UX pitfalls — generator smoke-tested (`mix eclipse.gen.plugin Foo && mix compile`) in CI; namespace collision check against `Eclipse.Plugins.*`.
**Research flag:** Skip — Phoenix `Mix.Generator` pattern is verbatim; `@spec` pass is mechanical.

### Phase Ordering Rationale

- **Hot path first:** Pitfall 7 (parser regression) is the only pitfall that can corrupt a feature silently with no compile-time signal. Property tests as a CI gate must be verified before new code touches `ConnectionHandler`.
- **Telemetry before new features:** Instrumentation built before new features means every subsequent phase ships with observability from day one. Retrofitting telemetry is more work and misses early production data.
- **Control channel before tap:** The tap toggle (`TapOn/TapOff`) is a control channel command. Building control channel first means the tap has its user-facing surface ready immediately.
- **Capture before replay:** Trivially required by dependency — replay needs files to replay from.
- **Replay in its own phase:** The `Eclipse.Clock` abstraction and CommandQueue sentinel decision are non-trivial design choices that should be scoped separately from the capture implementation.
- **DX last (or parallel):** Plugin author DX has no runtime dependencies and does not block any other phase.

### Research Flags

Needs `--research-phase` during planning:
- **Phase 6 (Replay + Divergence Detection):** `Eclipse.Clock` abstraction shape needs explicit design; CommandQueue sentinel decision (disable vs synthetic echo injection) needs validation; golden snapshot file format needs to be pinned before implementation.

Standard patterns — skip research phase:
- **Phase 1:** Targeted fixes to known code issues; patterns established in v1.0.
- **Phase 2:** BEAM telemetry is well-documented; call-site placement fully mapped in ARCHITECTURE.md.
- **Phase 3:** Direct clone of `Eclipse.Plugins.Ping` pattern; zero new abstractions.
- **Phase 4:** Architecture fully specified; risk is implementation detail, not design ambiguity.
- **Phase 5:** PubSub tap pattern is established; bounded subscriber design is straightforward.
- **Phase 7:** `Mix.Generator` scaffold follows Phoenix pattern verbatim; `@spec` pass is mechanical.

## Confidence Assessment

| Area | Confidence | Notes |
|------|------------|-------|
| Stack | HIGH | Only 3 new deps; all confirmed on Hex.pm with version dates. Stdlib tools confirmed against official Mix/Elixir docs. |
| Features | HIGH | All "already done" dependencies verified by direct source reading. Feature scope is conservative and grounded in the existing API surface. |
| Architecture | HIGH | Researcher read actual source files for all modified components. Component boundaries are exact, not inferred. Supervision tree placement confirmed against `application.ex`. |
| Pitfalls | HIGH | Grounded in BEAM platform specifics (refc binary semantics, `:telemetry` synchronous execution model, `Registry.dispatch/3` synchronous iteration) confirmed against official docs and CLAUDE.md invariants. |

**Overall confidence:** HIGH

### Gaps to Address

- **`Eclipse.Clock` abstraction shape:** Not fully designed in this research. The exact API and how `Eclipse.Timers` and `BT.Loop` reference it needs a design decision. Flag for `--research-phase` on Phase 6.
- **CommandQueue sentinel mode in replay:** Two valid options (disable tracking vs inject synthetic echoes) with different trade-offs. Decide in Phase 6 design.
- **Golden snapshot file format:** Ordered list of `{type, content}` tuples with `term_to_binary/1` is the recommended default, but needs to be pinned before Phase 6 implementation.
- **`telemetry_poller` measurement set:** Which VM measurements and at what polling interval is unspecified. Low-stakes; decide during Phase 2 planning without research.

## Sources

### Primary (HIGH confidence)
- Direct codebase reading: `lib/eclipse/connection_handler.ex`, `lib/eclipse/transport.ex`, `lib/eclipse/telnet_parser.ex`, `lib/eclipse/events.ex`, `lib/eclipse/middleware.ex`, `lib/eclipse/middleware/trigger_dispatcher.ex`, `lib/eclipse/bt/loop.ex`, `lib/eclipse/plugins/ping.ex`, `lib/eclipse/plugins/command_queue.ex`, `lib/eclipse/application.ex`, `lib/eclipse/segment.ex`
- Hex.pm package pages: telemetry 1.4.2, telemetry_metrics 1.1.0, telemetry_poller 1.3.0 (versions confirmed May/Jul 2025 – Jan 2025)
- [Telemetry.Metrics.ConsoleReporter docs](https://hexdocs.pm/telemetry_metrics/Telemetry.Metrics.ConsoleReporter.html)
- [Mix.Generator docs](https://hexdocs.pm/mix/Mix.Generator.html)
- [disk_log Erlang kernel docs](https://www.erlang.org/doc/apps/kernel/disk_log.html)
- CLAUDE.md invariants (hot-path process model, ETS layout, atom-table safety, wire protocol)

### Secondary (MEDIUM confidence)
- mitmproxy architecture: [DeepWiki](https://deepwiki.com/mitmproxy/mitmproxy) — replay and tap design patterns
- ExVCR / ReqCassette pattern — record/replay fixture shape for ExUnit integration
- Mudlet wiki, TinTin++ manual, MUSHclient — prior art comparison for debug tap and control channel
- Event sourcing / deterministic replay: [Martin Fowler](https://martinfowler.com/eaaDev/EventSourcing.html)

---
*Research completed: 2026-06-10*
*Ready for roadmap: yes*
