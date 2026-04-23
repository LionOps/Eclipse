# Roadmap: Eclipse

## Overview

Eclipse is built in ten phases that move from raw TCP byte forwarding up through a full combat intelligence system. The first two phases establish the proxy as a working telnet intermediary. Phases 3-4 add the plugin framework and configuration/persistence layer. Phases 5-6 build the stream processing pipelines and pattern matching engine. Phase 7 adds the event system, timers, and hot-reload capability. Phase 8 introduces client transport protocols and command queuing. The final two phases deliver combat intelligence (probabilistic tracking, behavior trees, DSL routes) and log capture/replay with divergence detection.

## Phases

- [x] **Phase 1: TCP Proxy Foundation** — Bare TCP proxy that accepts a client, connects to a server, and forwards bytes bidirectionally
- [x] **Phase 1.1: CI Pipeline (INSERTED)** — GitHub Actions CI: test coverage, formatter, Credo, Dialyzer
- [x] **Phase 2: Telnet Protocol Layer** — Telnet option negotiation, MCCP2 decompression, GMCP parsing, line splitting, and ANSI handling
- [x] **Phase 3: Plugin Framework** — OTP-supervised plugin processes with crash isolation, lifecycle management, and dependency ordering
- [x] **Phase 4: Configuration & Profiles** — Per-plugin config, character profiles, ETS shared state, and persistent storage
- [ ] **Phase 5: Stream Processing Pipelines** — Dual-direction processing pipelines with priority ordering and copy-on-write safety
- [ ] **Phase 6: Triggers, Aliases & Pattern Matching** — Regex triggers, aliases, proxy commands, multi-line chains, named patterns, and highlighter
- [ ] **Phase 7: Events, Timers & Hot Reload** — PubSub event system, timer-based scheduling, prompt evaluation loop, and live code reloading
- [ ] **Phase 8: Client Transport & Command Queuing** — Pluggable client transport protocols and game command queue management
- [ ] **Phase 9: Combat Intelligence** — Probabilistic state tracking, behavior tree engine, Elixir DSL routes, and runtime overrides
- [ ] **Phase 10: Log Capture & Replay** — Combat session recording, log replay through route engine, and divergence detection

## Phase Details

### Phase 5: Stream Processing Pipelines
**Goal**: Server-to-client and client-to-server data flows through ordered plugin pipelines where each plugin can inspect and transform the stream
**Depends on**: Phase 3
**Requirements**: STR-01, STR-02, STR-03, STR-04, STR-11
**Success Criteria** (what must be TRUE):
  1. Two separate pipelines (server-to-client and client-to-server) process data through subscribed plugins
  2. Plugins declare which pipeline(s) they subscribe to and process data in declared priority order
  3. A plugin in the pipeline can pass through, gag (suppress), edit, or inject lines into the stream
  4. If a plugin handler crashes mid-pipeline, the original unmodified data passes through (copy-on-write safety)
**Plans**: 5 plans

Plans:
- [x] 05-01-PLAN.md — Wave 0 test scaffolding (pipeline_test.exs, pipeline test plugins)
- [x] 05-02-PLAN.md — Plugin macro: @eclipse_pipelines/@eclipse_priority, handle_call bridge, tightened callbacks
- [x] 05-03-PLAN.md — PluginManager pipeline lists + dispatch_gmcp/1
- [x] 05-04-PLAN.md — Eclipse.Pipeline pure module (run_server/2, run_client/2, crash-safe)
- [x] 05-05-PLAN.md — ConnectionHandler wiring (server pipeline, client pipeline, GMCP dispatch)


### Phase 6: Triggers, Aliases & Pattern Matching
**Goal**: Users can define regex triggers on game output, aliases that expand client input, proxy-intercepted commands, multi-line trigger chains, and text highlighting
**Depends on**: Phase 5
**Requirements**: STR-05, STR-06, STR-07, STR-08, STR-09, STR-10
**Decisions**:
- STR-07 (proxy commands): client→proxy communication is GMCP-only. Remove the `#eclipse` text-prefix mechanism entirely. The proxy intercepts outbound GMCP on the client→server path, consumes `Eclipse.*` packages locally, forwards everything else. Removes: `proxy_command?/1`, `PluginManager.dispatch_command/1`, `handle_cast({:proxy_command})`. See SEED-001.

### Phase 7: Events, Timers & Hot Reload
**Goal**: PubSub event system, timer-based scheduling, prompt evaluation loop, and live code reloading without dropping the telnet connection
**Depends on**: Phase 3
**Requirements**: TMR-01, TMR-02, TMR-03, EVT-01, EVT-02, HOT-01, HOT-02

### Phase 8: Client Transport & Command Queuing
**Goal**: Pluggable client transport protocols and game command queue management
**Depends on**: Phase 5
**Requirements**: CMB-01, CMB-02

### Phase 9: Combat Intelligence
**Goal**: Probabilistic state tracking, behavior tree engine, Elixir DSL routes, and runtime overrides
**Depends on**: Phases 7, 8
**Requirements**: CMB-03 through CMB-08

### Phase 10: Log Capture & Replay
**Goal**: Combat session recording, log replay through route engine, and divergence detection
**Depends on**: Phase 9
**Requirements**: LOG-01 through LOG-04
