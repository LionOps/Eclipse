# Eclipse

## What This Is

Eclipse is an Elixir-based MUD proxy system that sits between a telnet client (e.g., Mudlet) and a MUD server (e.g., Aetolia). It intercepts bidirectional communication streams, interprets game data (text lines, GMCP, telnet protocols), and acts on it through a plugin system. The core is mud-agnostic and client-agnostic; game-specific logic lives entirely in plugins.

## Core Value

A reliable, extensible proxy with a plugin architecture that enables game automation — from simple state tracking to complex combat systems — without being limited by client-side performance or language constraints.

## Requirements

### Validated

(None yet — ship to validate)

### Active

- [ ] Telnet proxy that connects to a MUD server and accepts client connections
- [ ] Bidirectional stream processing with decompression (MCCP2) and line splitting
- [ ] GMCP protocol parsing and subnegotiation
- [ ] Two distinct processing pipelines: server-to-client and client-to-server
- [ ] Plugin framework with OTP supervision (isolated processes, crash recovery)
- [ ] Plugins declare which pipeline(s) they subscribe to
- [ ] Plugin pipeline with priority ordering — each plugin sees (possibly modified) output of the previous
- [ ] Plugins can pass through, gag (remove), edit, or inject lines
- [ ] Shared state between plugins via ETS or equivalent (e.g., triage reads mapper's room data)
- [ ] Proxy command layer — intercept client commands (e.g., `setmount x`) before they reach the server
- [ ] Persistent configuration and profiles (per-character, per-game)
- [ ] Pluggable transport protocol for proxy-to-client communication (GMCP, inline text injection, etc.)
- [ ] Hot code reloading — reload plugins without dropping the telnet connection
- [ ] Timer system for time-based triggers (not just prompt-driven)
- [ ] Prompt-driven evaluation loop for combat/automation decisions
- [ ] Pattern matching engine for game text (regex triggers on lines)
- [ ] Event/PubSub system for plugins to subscribe to typed events (GMCP messages, line events, state changes)
- [ ] Log capture for replay and review

### Out of Scope

- Client UI implementation (Mudlet/Lua) — separate product, communicates via proxy transport protocol
- Real-time combat routes for v1 core — plugin concern, not core proxy
- Server-side curing logic — game-specific, handled by plugins
- Multi-server connections (one proxy instance = one server connection)
- Web dashboard or admin UI

## Context

### Reference Systems

Three reference implementations inform the design:

1. **another project** (Lua/Mudlet) — monolithic client-side system for Aetolia. 90k lines. Covers: target calling, per-class offense (`snd.attack_function()`), affliction tracking with cure/resist/undo detection, GMCP handling (items, players, rooms), command queuing, defense management, bashing. Demonstrates the breadth of game-specific logic that plugins must support. Located at `~/Downloads/another project.xml`.

2. **the reference proxy** (Python proxy) — async proxy with clean architecture. Core handles telnet/GMCP/connections. Plugin system with entry-point discovery, `plugin.yaml` metadata, hot-reloading, decorator-based triggers (`@match.trigger`, `@match.alias`, `@match.hook`), Blinker-based signals. Plugins: aetolia, battle/scuffle (probabilistic affliction tracking via bitstate), triage, hunting, ui, fishing, whois, highlighter, data. Profiles via YAML. Located at `the reference proxy source`.

3. **the reference BT engine** (Rust) — combat log analyzer with behavior tree (BT) engine. NOT a proxy — validates BTs against combat logs. Key concepts: declarative JSON behavior trees (Selector/Sequence/Predicate/Action), immutable timeline branching for state simulation, divergence detection (predicted vs observed), venom priority stacks with dynamic push/pop, cross-subtree hints, 19 class implementations. Located at `the reference BT engine source`.

### Key Design Insights from References

- **the reference proxy's matchables system** (triggers, aliases, hooks with decorators) is the closest model for Eclipse's pattern matching
- **the reference proxy's plugin isolation** (per-plugin matchable groups, config, signals) maps well to OTP supervision trees
- **the reference BT engine's behavior trees** inform the combat DSL — JSON-based declarative routes are maintainable and hot-reloadable
- **the reference BT engine's divergence detection** enables the log replay/review feature
- **another project's breadth** shows the scope of game-specific logic: affliction databases, class-specific attack patterns, cure tracking, defense management, item tracking, group coordination

### Game Domain (Aetolia)

- Telnet-based MUD with GMCP protocol for structured data
- Complex combat: affliction/curing systems, class-specific abilities, limb damage, venom stacking
- Server-side curing ("firstaid") with configurable curesets — hybrid with client-side overrides
- Illusions exist — state tracking must handle imperfect information
- Incompatible state combinations provide deduction opportunities
- Extensive in-game help system that could be scraped for machine-readable game data
- Combat loop is prompt-driven but timers also needed
- PVP "routes" are combat scripts — decision trees/state machines with priority lists
- 19+ character classes with distinct mechanics

### Planned Plugins

**Core functionality:**
- **Mapper** — room/area tracking, pathfinding
- **Logger** — configurable fidelity logging, log storage for replay
- **Comms** — channel/tell management, filtering, history
- **Prompt** — prompt parsing and enrichment
- **Aliases** — proxy-level command shortcuts and expansions
- **Knowledge/Docs** — query game help system, parse into structured data, track game changes

**Game-specific (Aetolia):**
- **Aetolia** — game data, GMCP mappings, room/item/player state
- **Triage** — advanced player state tracking, affliction management, hybrid curing decisions
- **Tracker** — enemy player state tracking with belief/confidence system for imperfect information
- **Basher** — automated NPC hunting with pathfinding
- **Combat** — route engine with hybrid DSL (data-driven JSON BTs + Elixir DSL + runtime overrides)
- **Defenses** — defense stack tracking and auto-reapplication

### Combat Route Architecture

Three-layer system evaluated in priority order:
1. **Runtime overrides** — commands from client to adjust mid-fight (e.g., "switch to pressure phase")
2. **Elixir DSL** — compiled modules for complex conditional logic, hot-reloadable
3. **Data-driven defaults** — JSON/TOML behavior trees for priority lists, venom stacks, basic branching

Routes are not just decision trees — they combine:
- State machine (high-level phases: opening, pressure, kill attempt)
- Priority lists within each phase
- Prompt-driven evaluation with timer-based state transitions
- Belief-based reasoning about opponent state under imperfect information

Log replay: save combat logs, replay through route engine, compare decisions (the reference BT engine's divergence model).

## Constraints

- **Tech stack**: Elixir/OTP — chosen for concurrency model, supervision trees, hot code reloading, process isolation
- **Protocol**: Telnet with GMCP, MCCP2 compression support
- **Client**: Must be client-agnostic (primary client is Mudlet, but no hard dependency)
- **Game**: Must be mud-agnostic at the core; game-specific logic in plugins only
- **Performance**: Must handle high-frequency combat data without lag — proxy adds latency on the critical path
- **Deployment**: Proxy and client run on the same machine (local proxy)

## Key Decisions

| Decision | Rationale | Outcome |
|----------|-----------|---------|
| Elixir/OTP for core | Concurrency, supervision, hot reload, process isolation — natural fit for proxy + plugin model | -- Pending |
| Plugin-per-process model | OTP supervision gives crash isolation; buggy plugin can't take down proxy | -- Pending |
| ETS for shared plugin state | Fast concurrent reads without message passing bottlenecks | -- Pending |
| Dual pipeline (S2C / C2S) | Clean separation; plugins declare which direction(s) they care about | -- Pending |
| Hybrid combat DSL | Data-driven for simple routes, Elixir DSL for complex logic, runtime overrides for live adjustment | -- Pending |
| Pluggable client transport | Core defines protocol interface; specific transports (GMCP, inline text) are swappable | -- Pending |
| JSON behavior trees for routes | Declarative, hot-reloadable, shareable, versionable — validated by the reference BT engine's approach | -- Pending |

## Evolution

This document evolves at phase transitions and milestone boundaries.

**After each phase transition** (via `/gsd:transition`):
1. Requirements invalidated? -> Move to Out of Scope with reason
2. Requirements validated? -> Move to Validated with phase reference
3. New requirements emerged? -> Add to Active
4. Decisions to log? -> Add to Key Decisions
5. "What This Is" still accurate? -> Update if drifted

**After each milestone** (via `/gsd:complete-milestone`):
1. Full review of all sections
2. Core Value check — still the right priority?
3. Audit Out of Scope — reasons still valid?
4. Update Context with current state

---
*Last updated: 2026-04-12 after initialization*
