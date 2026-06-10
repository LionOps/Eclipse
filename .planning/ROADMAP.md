# Roadmap: Eclipse

## Milestones

- ✅ **v1.0 Proxy Core** — Phases 1–9 (shipped 2026-06-09) — [archive](milestones/v1.0-ROADMAP.md)
- 🚧 **v2.0 Developer Tooling** — Phases 10–16 (active)
- 📋 **v3.0 Aetolian Implementation** — (planned)

## Phases

<details>
<summary>✅ v1.0 Proxy Core (Phases 1–9) — SHIPPED 2026-06-09</summary>

- [x] Phase 1: TCP Proxy Foundation (3 plans) — completed 2026-04-12
- [x] Phase 1.1: CI Pipeline — completed 2026-04-12
- [x] Phase 2: Telnet Protocol Layer — completed 2026-04-xx
- [x] Phase 3: Plugin Framework — completed 2026-04-xx
- [x] Phase 4: Configuration & Profiles — completed 2026-04-xx
- [x] Phase 5: Stream Processing Pipelines (5 plans, incl. 5.1–5.3) — completed 2026-05-xx
- [x] Phase 6: Triggers, Aliases & Pattern Matching (8 plans) — completed 2026-05-04
- [x] Phase 6.1: Long-running chain controls (8 plans) — completed 2026-05-19
- [x] Phase 6.2: Trigger enable/disable + one-shot effects (6 plans) — completed 2026-05-20
- [x] Phase 6.3: Chain cancellation handler decorator (5 plans) — completed 2026-05-26
- [x] Phase 6.4: Back-compat audit and removal (9 plans) — completed 2026-05-28
- [x] Phase 7: Events, Timers & Hot Reload (6 plans) — completed 2026-06-01
- [x] Phase 8: Client Transport & Command Queuing (3 plans) — completed 2026-06-02
- [x] Phase 9: Combat Intelligence — BT SDK (5 plans) — completed 2026-06-09

See [milestones/v1.0-ROADMAP.md](milestones/v1.0-ROADMAP.md) for full phase details.

</details>

### 🚧 v2.0 Developer Tooling (Phases 10–16)

- [ ] **Phase 10: Hot-Path Hardening** — Chunk-wise telnet scanner, config-default injection, cross-kind ID collision detection, crash containment, GMCP property tests
- [ ] **Phase 11: Telemetry Instrumentation** — `:telemetry` spans on parser/chain/BT/queue, VM poller, stats GMCP push
- [ ] **Phase 12: GMCP Control Channel** — Eclipse.Plugins.Control: status, reload, trigger list, plugin enable/disable, BT status
- [ ] **Phase 13: Session Capture** — Async log writer, binary frame format, ECHO-state redaction, filter API, ExUnit fixture helper
- [ ] **Phase 14: Debug Tap & Session Inspector** — Live segment stream, trigger decision trace, per-stage chain trace, bounded delivery
- [ ] **Phase 15: Replay & Divergence Detection** — ReplayTransport, ReplayDriver, Eclipse.Clock abstraction, divergence diff, golden snapshots
- [ ] **Phase 16: Plugin Author DX** — README, author guide, scaffold generators, @spec pass, example plugins

### 📋 v3.0 Aetolian Implementation (Planned)

Seed scope: AET-01..07 (see Phase Details below and REQUIREMENTS.md).

## Phase Details

### Phase 10: Hot-Path Hardening
**Goal**: The proxy handles malformed data and edge-case plugin configurations without crashing or introducing regressions
**Depends on**: Nothing (first v2.0 phase — builds on shipped v1.0)
**Requirements**: HRD-01, HRD-02, HRD-03, HRD-04, HRD-05, HRD-06
**Success Criteria** (what must be TRUE):
  1. Telnet parser processes a normal-mode text payload via chunk scanning rather than per-byte recursion, and all existing IAC edge-case property tests continue to pass
  2. A plugin that omits `@eclipse_config` starts without error — the framework injects an empty default schema instead of crashing
  3. Registering a trigger and a chain with the same `{owner, id}` pair produces a visible collision warning at registration time
  4. When the dispatcher restarts and previously-registered imperative triggers are gone, a warning is logged identifying the dropped triggers
  5. A crash inside `process_server_events`/`process_client_events` closes the connection cleanly and releases zlib state instead of leaking
  6. Malformed JSON, unicode edge cases, and null bytes in GMCP subneg payloads are covered by property-based tests and never crash the parser
**Plans**: TBD

### Phase 11: Telemetry Instrumentation
**Goal**: Eclipse's hot-path performance is continuously measurable and viewable from the client without touching IEx
**Depends on**: Phase 10
**Requirements**: TEL-01, TEL-02, TEL-03, TEL-04, TEL-05, TEL-06
**Success Criteria** (what must be TRUE):
  1. Telnet parse, middleware chain execution, and BT tick each emit `:telemetry` span events; a benchmark confirms handler overhead stays within the existing latency gate
  2. CommandQueue depth is emitted as a telemetry measurement on every append, visible to any attached handler
  3. Each middleware stage emits its own latency span carrying `%{stage: module}` metadata so per-plugin timing is distinguishable
  4. The client receives periodic `Eclipse.Debug.Stats` GMCP packets with aggregated latency and throughput numbers without any IEx interaction
  5. Parser throughput (segments per second, broken down by type) is tracked and included in the stats packet
  6. VM measurements (process count, memory) are collected via `telemetry_poller` and included in stats
**Plans**: TBD

### Phase 12: GMCP Control Channel
**Goal**: The user can inspect and control the running proxy from Mudlet without leaving the game client
**Depends on**: Phase 10
**Requirements**: CTL-01, CTL-02, CTL-03, CTL-04, CTL-05, CTL-06
**Success Criteria** (what must be TRUE):
  1. Sending `Eclipse.Proxy.Status` GMCP from the client returns proxy version, uptime, and plugin list without any IEx session
  2. Sending `Eclipse.Proxy.Reload` with a plugin name hot-reloads that plugin and confirms success or reports the error back to the client
  3. Sending `Eclipse.Proxy.Triggers` returns the current list of registered triggers and chains with their IDs and enabled states
  4. Sending `Eclipse.Debug.TapOn` / `TapOff` GMCP toggles the debug tap on and off from the client
  5. Sending `Eclipse.BT.Status` returns the current BT loop state (running/paused, active hints) for any named route
  6. Sending `Eclipse.Proxy.Plugins` with an enable/disable payload toggles the named plugin without restarting the proxy
**Plans**: TBD
**UI hint**: yes

### Phase 13: Session Capture
**Goal**: The user can record a live session to disk for later replay or regression testing, with no impact on connection latency
**Depends on**: Phase 10
**Requirements**: CMB-09, CMB-12, CMB-13
**Success Criteria** (what must be TRUE):
  1. Starting capture writes decoded segments with timestamps to an append-only log file via an async writer; the hot path never blocks on disk I/O
  2. Large binaries from the zlib decompressor are copied at the capture boundary so the recorder cannot pin the full inflate buffer in memory
  3. Client-direction `:line` segments during an ECHO-suppressed window (password entry) are redacted in the log, not stored in plaintext
  4. The user can replay only a filtered subset of a recording by specifying source, segment type, or GMCP header prefix at load time
  5. A recording placed under `test/fixtures/sessions/` is loadable as an ExUnit fixture via a single provided helper call
**Plans**: TBD

### Phase 14: Debug Tap & Session Inspector
**Goal**: The user can see exactly what the proxy sees — decoded segments, trigger decisions, and per-stage chain traces — streamed live to the client
**Depends on**: Phase 12, Phase 13
**Requirements**: DBG-01, DBG-02, DBG-03, DBG-04, DBG-05
**Success Criteria** (what must be TRUE):
  1. When the tap is enabled (via `Eclipse.Debug.TapOn` GMCP), decoded segments with type, source, content, and GMCP payloads stream to the client in real time; the tap is silent by default
  2. While the tap is active, the client receives a trigger decision notification for each segment showing which triggers matched, and whether a gag or replace was applied
  3. The user can filter the tap stream to a specific segment type or GMCP header prefix without restarting the tap
  4. The client receives a per-stage chain trace for each tapped segment showing pass/gag/replace at every middleware stage
  5. A slow or unresponsive tap subscriber does not stall or crash the connection — delivery is bounded and the tap auto-disables if the subscriber falls behind
**Plans**: TBD
**UI hint**: yes

### Phase 15: Replay & Divergence Detection
**Goal**: The user can replay a recorded session through the proxy's trigger and route engine without a live MUD connection, and detect when behavior changes
**Depends on**: Phase 13
**Requirements**: CMB-10, CMB-11
**Success Criteria** (what must be TRUE):
  1. A recorded session replays through the full trigger and route engine using prompt-boundary stepping, producing the same CommandQueue outputs as the original session, without a live MUD connection
  2. The replay harness is usable directly from ExUnit as a fixture — a test can replay a session and assert on route outputs without any live network connection
  3. Comparing a replay run against a golden snapshot produces a structured diff of diverging commands and segments; fields listed in the ignore-key config (e.g., `epoch`, `id`, `token`) are excluded from the comparison
**Plans**: TBD

> **Research needed before planning this phase.** Two design decisions are unresolved:
> (1) `Eclipse.Clock` abstraction shape — `BT.Loop` and `Eclipse.Timers` use `System.monotonic_time/0`; replay requires a swappable clock backend. The exact module API and injection mechanism need a design pass.
> (2) CommandQueue sentinel mode during replay — options are (a) disable echo-sentinel tracking so the queue transitions immediately to `ready`, or (b) inject synthetic echo acknowledgements. Each has different implications for replay fidelity and CommandQueue state machine coverage.
> Run `/gsd-research-phase 15` before `/gsd-plan-phase 15`.

### Phase 16: Plugin Author DX
**Goal**: A new Eclipse plugin author can understand, scaffold, and ship a working plugin using only the project's own documentation and tooling
**Depends on**: Phase 11, Phase 12
**Requirements**: DX-01, DX-02, DX-03, DX-04, DX-05, DX-06
**Success Criteria** (what must be TRUE):
  1. README describes what Eclipse is, how to run it, and includes a working 20-line plugin example a new user can copy-paste and run
  2. The plugin author guide covers every DSL macro, the plugin lifecycle, the hot-reload contract, and middleware priority conventions with worked examples
  3. Running `mix eclipse.gen.plugin MyPlugin` scaffolds a compilable plugin skeleton with a config schema, one `oc_match`, and a matching test file
  4. Running `mix eclipse.gen.route MyRoute` scaffolds a compilable BT route skeleton
  5. Dialyzer passes clean against `@spec` annotations on all public API surface: Eclipse.Plugin, Triggers, Events, Timers, BT.Route, BT.Controller, CommandQueue
  6. The example plugins directory ships working ping-pong and stat-tracking examples that compile, pass tests, and serve as integration test subjects
**Plans**: TBD

---

## v3.0 Aetolian Implementation (Planned)

Seed scope from REQUIREMENTS.md future requirements:

- **AET-01**: Aetolia StateProviders — balance/eq, vitals, afflictions, limb damage
- **AET-02**: Full Aetolia plugin suite
- **AET-03**: `Eclipse.Plugins.Core.Wrapper` node type (deferred from Phase 9)
- **AET-04**: BT cooldown/rate-limit decorator node
- **AET-05**: Crash-safe plugin state persistence
- **AET-06**: Game data → Elixir conversion layer
- **AET-07**: Documented Aetolia GMCP event catalog (guide appendix)

Phases to be derived when this milestone is planned via `/gsd-new-milestone`.

---

## Backlog (999.x)

Parking lot for ideas captured outside the active milestone. Promote via `/gsd-review-backlog` when ready.

### Phase 999.1: Coverage refactor — Plugin macro parser extraction

**Goal**: Lift total project coverage from 84% → ≥90% by making `Eclipse.Plugin`'s macro CompileError catch-alls unit-testable. Currently `:cover` cannot track macro expansion invoked from `Code.eval_string`, so the arity 2/3/4 catch-alls in `oc_match` / `oc_then` / `oc_then_maybe` (~40 lines of CompileError raises) are exercised by tests but invisible to coverage tooling. Documented in mix.exs `summary: [threshold: 84]` comment.

**Captured**: 2026-05-05. **Trigger**: when next macro-touching phase lands, or when CI threshold becomes load-bearing for release gate.

**Decisions**:

- **Approach (recommended)**: extract macro parsing to `Eclipse.Plugin.Parser` module — `defmacro oc_match(spec, flags...)` becomes a thin shell calling `Parser.parse_match!/3`, which raises CompileError from a regular function unit-testable via `assert_raise`. Side benefit: macro logic becomes inspectable and debuggable outside compilation context.
- **Alternative rejected**: `ignore_modules: [Eclipse.Plugin]` — drops all Plugin coverage tracking including the genuinely-runtime helpers (`build_step!`, `validate_chain!`, etc.). Bad trade.
- **Alternative rejected**: accept structural cap at 84%. Honest but doesn't reach 90.

**Scope tiers** (each tier independent; can be cherry-picked):

1. **Tier 1 — Quick wins** (~30 min, +0.1%): MatchContext nil-step branch, Segment nil-flags branch, Triggers `:undefined` ETS arms (~4 lines total). Trivial; rounding error alone.
2. **Tier 2 — Module gap closure** (~2-3 days, +1-1.5%): ConnectionHandler protocol edges (IAC EOR prompt termination, MCCP2 subneg defensive arm, unknown telnet command re-encoding) + PluginManager lifecycle edges (re-discovery on restart, dispatcher retry exhaustion, `:DOWN`-with-no-replacement). Bulk of work is building a telnet test-fixture helper (raw byte injection through socket pair).
3. **Tier 3 — Plugin parser refactor** (~3-5 days, +2.5%): the actual blocker. Extract macro parsing as described above. Required to cross 86%.

**Effort estimate**: ~1 week of focused work to hit 90% (all three tiers). Tier 1+2 alone won't cross 86%.

**UAT regression target**: `mix test --include benchmark --cover` reports ≥90% total; `mix.exs` threshold ratchets to 90.

**Plans**: TBD.

---

## Progress Table

| Phase | Plans Complete | Status | Completed |
|-------|----------------|--------|-----------|
| 10. Hot-Path Hardening | 0/? | Not started | - |
| 11. Telemetry Instrumentation | 0/? | Not started | - |
| 12. GMCP Control Channel | 0/? | Not started | - |
| 13. Session Capture | 0/? | Not started | - |
| 14. Debug Tap & Session Inspector | 0/? | Not started | - |
| 15. Replay & Divergence Detection | 0/? | Not started | - |
| 16. Plugin Author DX | 0/? | Not started | - |
