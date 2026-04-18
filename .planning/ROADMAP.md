# Roadmap: Eclipse

## Overview

Eclipse is built in ten phases that move from raw TCP byte forwarding up through a full combat intelligence system. The first two phases establish the proxy as a working telnet intermediary. Phases 3-4 add the plugin framework and configuration/persistence layer. Phases 5-6 build the stream processing pipelines and pattern matching engine. Phase 7 adds the event system, timers, and hot-reload capability. Phase 8 introduces client transport protocols and command queuing. The final two phases deliver combat intelligence (probabilistic tracking, behavior trees, DSL routes) and log capture/replay with divergence detection.

## Phases

**Phase Numbering:**
- Integer phases (1, 2, 3): Planned milestone work
- Decimal phases (2.1, 2.2): Urgent insertions (marked with INSERTED)

Decimal phases appear between their surrounding integers in numeric order.

- [ ] **Phase 1: TCP Proxy Foundation** - Bare TCP proxy that accepts a client, connects to a server, and forwards bytes bidirectionally
- [ ] **Phase 2: Telnet Protocol Layer** - Telnet option negotiation, MCCP2 decompression, GMCP parsing, line splitting, and ANSI handling
- [ ] **Phase 3: Plugin Framework** - OTP-supervised plugin processes with crash isolation, lifecycle management, and dependency ordering
- [ ] **Phase 4: Configuration & Profiles** - Per-plugin config, character profiles, ETS shared state, and persistent storage
- [ ] **Phase 5: Stream Processing Pipelines** - Dual-direction processing pipelines with priority ordering and copy-on-write safety
- [ ] **Phase 6: Triggers, Aliases & Pattern Matching** - Regex triggers, aliases, proxy commands, multi-line chains, named patterns, and highlighter
- [ ] **Phase 7: Events, Timers & Hot Reload** - PubSub event system, timer-based scheduling, prompt evaluation loop, and live code reloading
- [ ] **Phase 8: Client Transport & Command Queuing** - Pluggable client transport protocols and game command queue management
- [ ] **Phase 9: Combat Intelligence** - Probabilistic state tracking, behavior tree engine, Elixir DSL routes, and runtime overrides
- [ ] **Phase 10: Log Capture & Replay** - Combat session recording, log replay through route engine, and divergence detection

## Phase Details

### Phase 1: TCP Proxy Foundation
**Goal**: A running Elixir application that a MUD client can connect to, which in turn connects to a MUD server, with raw bytes flowing in both directions
**Depends on**: Nothing (first phase)
**Requirements**: NET-01, NET-02, NET-03
**Success Criteria** (what must be TRUE):
  1. User can start the proxy and it listens on a configurable local port
  2. User can connect Mudlet to the proxy and the proxy connects to a configured MUD server
  3. User can log into the MUD through the proxy and play normally with raw byte forwarding
**Plans**: 3 plans

Plans:
- [x] 01-01-PLAN.md — Mix project setup, Elixir install, Transport behaviour, test scaffolds
- [x] 01-02-PLAN.md — Ranch listener, ConnectionHandler (bidirectional forwarding), full test suite
- [x] 01-03-PLAN.md — Live end-to-end verification with Mudlet and Aetolia

### Phase 01.1: Create CI to enforce tests and other quality checks (INSERTED)

**Goal:** GitHub Actions CI pipeline that enforces four quality gates on every PR and push to main: test coverage (90%), formatter compliance, Credo linting, and Dialyzer type checking — with PLT caching so cold builds only happen once per Elixir/OTP version change
**Requirements**: D-01, D-02, D-03, D-04, D-05, D-06, D-07
**Depends on:** Phase 1
**Plans:** 2/2 plans complete

Plans:
- [x] 01.1-01-PLAN.md — Add dialyxir + credo deps to mix.exs, configure PLT paths, generate and tune .credo.exs
- [x] 01.1-02-PLAN.md — Create .github/workflows/ci.yml with three parallel jobs (test, quality, dialyzer)

### Phase 2: Telnet Protocol Layer
**Goal**: The proxy understands telnet protocols -- it negotiates options, decompresses MCCP2 streams, parses GMCP messages, splits lines on boundaries, and handles ANSI codes
**Depends on**: Phase 1
**Requirements**: NET-04, NET-05, NET-06, NET-07, NET-08, NET-09, NET-10
**Success Criteria** (what must be TRUE):
  1. Proxy negotiates telnet options (GMCP, MCCP2, EOR, TTYPE, NAWS) with the server on behalf of the client
  2. Compressed server output (MCCP2) is decompressed transparently -- client sees readable text
  3. GMCP messages are parsed from telnet subnegotiations into structured {header, body} data and forwarded to the client
  4. Server output is split into discrete lines on \r\n boundaries with prompts detected via IAC GA/EOR
  5. User can attach an IEx remote shell to the running proxy process for live inspection
**Plans**: TBD

Plans:
- [ ] 02-01: TBD
- [ ] 02-02: TBD
- [ ] 02-03: TBD

### Phase 3: Plugin Framework
**Goal**: Plugins run as individually supervised OTP processes that can be loaded, started, stopped, and unloaded -- a crashing plugin never takes down the proxy or other plugins
**Depends on**: Phase 2
**Requirements**: PLG-01, PLG-02, PLG-03, PLG-10, PLG-11
**Success Criteria** (what must be TRUE):
  1. A plugin module implementing the Eclipse.Plugin behaviour can be loaded and started as a supervised process
  2. A deliberately crashing plugin restarts automatically without affecting the proxy connection or other running plugins
  3. Plugins can be stopped and unloaded cleanly at runtime (state cleanup, resource release)
  4. Plugins that declare dependencies are loaded after their dependencies, and fail to load if dependencies are missing
**Plans**: 3 plans

Plans:
- [x] 03-01-PLAN.md — Eclipse.Plugin behaviour + macro, PluginRegistry, PluginSupervisor, test fixtures (PLG-11, PLG-01, PLG-02)
- [x] 03-02-PLAN.md — Eclipse.PluginManager lifecycle API + dependency ordering via :digraph (PLG-01, PLG-02, PLG-03, PLG-10)
- [x] 03-03-PLAN.md — Application wiring, ConnectionHandler lifecycle notifications, end-to-end tests (all PLG requirements)

### Phase 4: Configuration & Profiles
**Goal**: Users can create per-character profiles that specify server, plugins, and settings -- plugins have persistent configuration and can share state through ETS
**Depends on**: Phase 3
**Requirements**: PLG-04, PLG-05, PLG-09, PER-01, PER-02, PER-03, PER-04
**Success Criteria** (what must be TRUE):
  1. User can create a character profile specifying server host/port, enabled plugins, and per-plugin config overrides
  2. Profile and plugin configuration persist across proxy restarts (stored on disk)
  3. User can update config at runtime via proxy commands (e.g., `setmount horse`) and changes persist
  4. Plugins can publish state to named ETS tables and other plugins can read that state without message passing
  5. Connection state and combat state reset cleanly on proxy restart while configuration survives
**Plans**: TBD

Plans:
- [ ] 04-01: TBD
- [ ] 04-02: TBD
- [ ] 04-03: TBD

### Phase 5: Stream Processing Pipelines
**Goal**: Server-to-client and client-to-server data flows through ordered plugin pipelines where each plugin can inspect and transform the stream
**Depends on**: Phase 3
**Requirements**: STR-01, STR-02, STR-03, STR-04, STR-11
**Success Criteria** (what must be TRUE):
  1. Two separate pipelines (server-to-client and client-to-server) process data through subscribed plugins
  2. Plugins declare which pipeline(s) they subscribe to and process data in declared priority order
  3. A plugin in the pipeline can pass through, gag (suppress), edit, or inject lines into the stream
  4. If a plugin handler crashes mid-pipeline, the original unmodified data passes through to the next plugin (copy-on-write safety)
**Plans**: TBD

Plans:
- [ ] 05-01: TBD
- [ ] 05-02: TBD
- [ ] 05-03: TBD

### Phase 6: Triggers, Aliases & Pattern Matching
**Goal**: Users can define regex triggers on game output, aliases that expand client input, proxy-intercepted commands, multi-line trigger chains, and text highlighting -- all powered by a reusable pattern matching engine
**Depends on**: Phase 5
**Requirements**: STR-05, STR-06, STR-07, STR-08, STR-09, STR-10
**Success Criteria** (what must be TRUE):
  1. A plugin can register regex triggers that fire callbacks when game output matches (with ANSI stripped for matching, preserved for display)
  2. A plugin can register aliases that match client input patterns and expand/replace before sending to the server
  3. Proxy commands (e.g., `#reload`, `#plugins`) are intercepted and handled by the proxy without forwarding to the server
  4. Multi-line trigger chains can match sequences of lines with optional gaps between them
  5. Named pattern substitutions (reusable regex fragments) can be shared across triggers, and a highlighter pipeline can colorize/annotate output before it reaches the client
**Plans**: TBD

Plans:
- [ ] 06-01: TBD
- [ ] 06-02: TBD
- [ ] 06-03: TBD
- [ ] 06-04: TBD

### Phase 7: Events, Timers & Hot Reload
**Goal**: Plugins communicate through typed events, schedule time-based actions independent of the prompt cycle, and can be reloaded on the fly without dropping the connection
**Depends on**: Phase 3, Phase 5
**Requirements**: PLG-06, PLG-07, PLG-08, TMR-01, TMR-02, TMR-03
**Success Criteria** (what must be TRUE):
  1. Plugins can subscribe to typed events (GMCP messages, line events, state changes) and receive notifications via PubSub
  2. Plugins can schedule timer callbacks at specific intervals or delays, independent of the prompt cycle
  3. A prompt-driven evaluation loop fires on each MUD prompt, enabling combat/automation decisions tied to the game tick
  4. Plugin source files can be reloaded at runtime without dropping the telnet connection, and file-watching auto-triggers reload during development
**Plans**: TBD

Plans:
- [ ] 07-01: TBD
- [ ] 07-02: TBD
- [ ] 07-03: TBD

### Phase 8: Client Transport & Command Queuing
**Goal**: The proxy can send structured data to the client through pluggable transports, and plugins can wrap game command queues with echo-tagged tracking and completion callbacks
**Depends on**: Phase 5, Phase 7
**Requirements**: CLI-01, CLI-02, CLI-03, CMB-01, CMB-02
**Success Criteria** (what must be TRUE):
  1. A pluggable transport interface allows different methods of sending data to the client (GMCP, inline text injection, etc.)
  2. Inline text injection transport sends formatted lines that client-side triggers can capture and act on
  3. GMCP transport sends structured data to the client for consumption by Mudlet scripts
  4. Plugins can queue game commands tied to balance/equilibrium with echo-tagged tracking, and receive callbacks on queue completion or failure
**Plans**: TBD

Plans:
- [ ] 08-01: TBD
- [ ] 08-02: TBD
- [ ] 08-03: TBD

### Phase 9: Combat Intelligence
**Goal**: The proxy can track opponent state probabilistically, handle illusions and deductions, and evaluate combat decisions through a three-layer system of behavior trees, Elixir DSL routes, and runtime overrides
**Depends on**: Phase 7, Phase 8
**Requirements**: CMB-03, CMB-04, CMB-05, CMB-06, CMB-07, CMB-08
**Success Criteria** (what must be TRUE):
  1. Opponent state is tracked with confidence scores (not binary flags) that decay over time and update on new evidence
  2. Impossible state combinations are detected and beliefs are reconciled (illusion/deduction handling)
  3. JSON-defined behavior trees with Selector/Sequence/Predicate/Action nodes evaluate correctly and produce combat actions
  4. Complex route logic can be written in Elixir DSL modules that compile and hot-reload alongside data-driven BTs
  5. Runtime overrides from the client (e.g., "switch to pressure phase") take priority over DSL and BT layers, and the three-layer priority system resolves correctly
**Plans**: TBD

Plans:
- [ ] 09-01: TBD
- [ ] 09-02: TBD
- [ ] 09-03: TBD
- [ ] 09-04: TBD

### Phase 10: Log Capture & Replay
**Goal**: Combat sessions are recorded with timestamps, can be replayed through the route engine, and divergences between recorded actions and BT decisions are detected and reported
**Depends on**: Phase 9
**Requirements**: CMB-09, CMB-10, CMB-11
**Success Criteria** (what must be TRUE):
  1. Combat sessions are captured as timestamped logs suitable for replay (all relevant events, GMCP, lines, state changes)
  2. A recorded session can be replayed through the route engine, producing the decisions the BT/DSL would have made
  3. Divergence detection compares actual actions taken during a session against what the current route engine would decide, and reports the differences
**Plans**: TBD

Plans:
- [ ] 10-01: TBD
- [ ] 10-02: TBD
- [ ] 10-03: TBD

## Progress

**Execution Order:**
Phases execute in numeric order: 1 -> 2 -> 3 -> 4 -> 5 -> 6 -> 7 -> 8 -> 9 -> 10

| Phase | Plans Complete | Status | Completed |
|-------|----------------|--------|-----------|
| 1. TCP Proxy Foundation | 0/3 | Not started | - |
| 2. Telnet Protocol Layer | 0/3 | Not started | - |
| 3. Plugin Framework | 0/3 | Not started | - |
| 4. Configuration & Profiles | 0/3 | Not started | - |
| 5. Stream Processing Pipelines | 0/3 | Not started | - |
| 6. Triggers, Aliases & Pattern Matching | 0/4 | Not started | - |
| 7. Events, Timers & Hot Reload | 0/3 | Not started | - |
| 8. Client Transport & Command Queuing | 0/3 | Not started | - |
| 9. Combat Intelligence | 0/4 | Not started | - |
| 10. Log Capture & Replay | 0/3 | Not started | - |
