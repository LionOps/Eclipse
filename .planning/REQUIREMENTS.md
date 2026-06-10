# Requirements: Eclipse — Milestone v2.0 Developer Tooling

**Defined:** 2026-06-10
**Core Value:** A reliable, extensible proxy with a plugin architecture that enables game automation without being limited by client-side performance or language constraints.

## v2.0 Requirements

Requirements for this milestone. Each maps to roadmap phases. ID numbering continues from v1.0 (CMB-01..08 shipped; NET/PLG/STR/TMR/CLI/PER closed).

### Hardening (HRD)

- [ ] **HRD-01**: Telnet parser processes normal-mode text via chunk-wise IAC scanning (no per-byte recursion); existing property tests and IAC edge-case tests still pass
- [ ] **HRD-02**: A plugin without `@eclipse_config` gets a default empty schema injected by `use Eclipse.Plugin` instead of crashing at app start
- [ ] **HRD-03**: Registering a trigger and a chain with the same `{owner, id}` emits a collision warning at registration time
- [ ] **HRD-04**: Dispatcher restart logs a warning when previously-registered imperative triggers were dropped
- [ ] **HRD-05**: A crash inside `process_server_events`/`process_client_events` closes the connection cleanly (zlib state released) instead of leaking
- [ ] **HRD-06**: GMCP parser has property-based tests proving malformed JSON, unicode, and null bytes never crash the parser

### Session Recording & Replay (CMB, continuing v1.0 numbering)

- [ ] **CMB-09**: User can record a session — decoded segments with timestamps written to an append-only log file by an async writer off the hot path, with `:binary.copy/1` at capture boundaries and password redaction during server-ECHO windows
- [ ] **CMB-10**: User can replay a recorded session through the proxy's trigger/route engine with prompt-boundary stepping, without a live MUD connection, including from ExUnit
- [ ] **CMB-11**: User can compare a replay run against a golden snapshot and see a structural diff of diverging commands/segments (with ignore-keys for volatile GMCP fields)
- [ ] **CMB-12**: User can restrict replay to a filtered subset of segments (by source, type, or GMCP header prefix)
- [ ] **CMB-13**: Recordings stored under `test/fixtures/sessions/` are loadable as ExUnit fixtures via a provided helper

### Telemetry (TEL)

- [ ] **TEL-01**: Hot-path stages (telnet parse, middleware chain, BT tick) emit `:telemetry` span events; handler overhead on the hot path stays within the performance gate
- [ ] **TEL-02**: CommandQueue depth is emitted as a telemetry measurement on each append
- [ ] **TEL-03**: Each middleware stage emits its own latency span with `%{stage: module}` metadata
- [ ] **TEL-04**: User can receive periodic aggregated stats in the client as `Eclipse.Debug.Stats` GMCP packets
- [ ] **TEL-05**: Parser throughput (segments/sec by type) is tracked and included in stats
- [ ] **TEL-06**: VM measurements (process/memory) are collected via telemetry_poller

### Session Inspector / Debug Tap (DBG)

- [ ] **DBG-01**: User can enable a live tap streaming decoded segments (type, source, content, GMCP payloads) to the client; tap is off by default
- [ ] **DBG-02**: User can see trigger decisions (matched/not, gag/replace applied) for segments while the tap is active
- [ ] **DBG-03**: User can filter the tap by segment type or GMCP header prefix
- [ ] **DBG-04**: User can see a per-stage chain trace (pass/gag/replace per middleware stage) for a tapped segment
- [ ] **DBG-05**: A slow or dead tap subscriber cannot stall or crash the connection (bounded delivery, auto-disable)

### GMCP Control Channel (CTL)

- [ ] **CTL-01**: User can query proxy status (version, uptime, plugin list) via `Eclipse.Proxy.Status` GMCP from the client
- [ ] **CTL-02**: User can reload a named plugin via `Eclipse.Proxy.Reload` GMCP
- [ ] **CTL-03**: User can list active triggers via `Eclipse.Proxy.Triggers` GMCP
- [ ] **CTL-04**: User can toggle the debug tap via `Eclipse.Debug.TapOn`/`TapOff` GMCP
- [ ] **CTL-05**: User can query BT loop state (paused, hints) via `Eclipse.BT.Status` GMCP
- [ ] **CTL-06**: User can enable/disable a plugin via `Eclipse.Proxy.Plugins` GMCP

### Plugin Author DX (DX)

- [ ] **DX-01**: README describes what Eclipse is, how to run it, and a 20-line plugin example
- [ ] **DX-02**: Plugin author guide covers each DSL macro, plugin lifecycle, hot-reload contract, and middleware priority conventions with worked examples
- [ ] **DX-03**: `mix eclipse.gen.plugin` scaffolds a working plugin skeleton (use Eclipse.Plugin, config schema, one oc_match, test file)
- [ ] **DX-04**: `mix eclipse.gen.route` scaffolds a BT route module skeleton
- [ ] **DX-05**: Public API surface (Eclipse.Plugin, Triggers, Events, Timers, BT.Route, BT.Controller, CommandQueue) has `@spec` coverage verified by Dialyzer
- [ ] **DX-06**: Example plugins directory ships working ping-pong and stat-tracking examples that double as integration test subjects

## Future Requirements (v3.0 Aetolian Implementation)

Tracked but not in the current roadmap.

### Aetolia (AET)

- **AET-01**: Aetolia StateProviders — balance/eq, vitals, afflictions, limb damage
- **AET-02**: Full Aetolia plugin suite
- **AET-03**: `Eclipse.Plugins.Core.Wrapper` node type (deferred from Phase 9)
- **AET-04**: BT cooldown/rate-limit decorator node
- **AET-05**: Crash-safe plugin state persistence
- **AET-06**: Game data → Elixir conversion layer
- **AET-07**: Documented Aetolia GMCP event catalog (guide appendix)

## Out of Scope

| Feature | Reason |
|---------|--------|
| Text-prefix proxy commands (`#eclipse ...`) | v1.0 decision reaffirmed: GMCP-only control channel; clean client/proxy boundary |
| JSON/TOML BT definitions | v1.0 decision reaffirmed: oc_* Route DSL + hot reload covers data-driven needs |
| Wall-clock timing replay | Non-deterministic; prompt-boundary stepping is the replay contract |
| Raw wire-byte capture/replay | MCCP2 state makes it infeasible; segment-layer capture is strictly better |
| OpenTelemetry / Prometheus / persisted metrics | Single-user local proxy; in-memory rolling windows suffice |
| Web/HTTP dashboard, Phoenix | Not a web application (standing decision) |
| Arbitrary Elixir eval via GMCP | RCE footgun; control channel exposes named operations only |
| Hex.pm publication | Eclipse is an application, not a library; API shapes unvalidated until v3.0 |

## Traceability

Which phases cover which requirements. Updated during roadmap creation.

| Requirement | Phase | Status |
|-------------|-------|--------|
| HRD-01 | Phase 10 | Pending |
| HRD-02 | Phase 10 | Pending |
| HRD-03 | Phase 10 | Pending |
| HRD-04 | Phase 10 | Pending |
| HRD-05 | Phase 10 | Pending |
| HRD-06 | Phase 10 | Pending |
| TEL-01 | Phase 11 | Pending |
| TEL-02 | Phase 11 | Pending |
| TEL-03 | Phase 11 | Pending |
| TEL-04 | Phase 11 | Pending |
| TEL-05 | Phase 11 | Pending |
| TEL-06 | Phase 11 | Pending |
| CTL-01 | Phase 12 | Pending |
| CTL-02 | Phase 12 | Pending |
| CTL-03 | Phase 12 | Pending |
| CTL-04 | Phase 12 | Pending |
| CTL-05 | Phase 12 | Pending |
| CTL-06 | Phase 12 | Pending |
| CMB-09 | Phase 13 | Pending |
| CMB-12 | Phase 13 | Pending |
| CMB-13 | Phase 13 | Pending |
| DBG-01 | Phase 14 | Pending |
| DBG-02 | Phase 14 | Pending |
| DBG-03 | Phase 14 | Pending |
| DBG-04 | Phase 14 | Pending |
| DBG-05 | Phase 14 | Pending |
| CMB-10 | Phase 15 | Pending |
| CMB-11 | Phase 15 | Pending |
| DX-01 | Phase 16 | Pending |
| DX-02 | Phase 16 | Pending |
| DX-03 | Phase 16 | Pending |
| DX-04 | Phase 16 | Pending |
| DX-05 | Phase 16 | Pending |
| DX-06 | Phase 16 | Pending |

**Coverage:**
- v2.0 requirements: 34 total (HRD-01..06 + CMB-09..13 + TEL-01..06 + DBG-01..05 + CTL-01..06 + DX-01..06)
- Mapped to phases: 34
- Unmapped: 0 ✓

> Note: The original coverage note said "31 total" — the actual count is 34. All 34 requirements are mapped.

---
*Requirements defined: 2026-06-10*
*Last updated: 2026-06-10 — traceability populated by roadmap creation*
