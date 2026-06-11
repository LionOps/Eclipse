# Milestone v1.0 — Proxy Core — Project Summary

**Generated:** 2026-06-10
**Purpose:** Team onboarding and project review
**Status:** ✅ SHIPPED 2026-06-09

---

## 1. Project Overview

Eclipse is a production-quality Elixir/OTP MUD proxy that sits between a telnet client (Mudlet) and a MUD server (Aetolia). It intercepts bidirectional communication streams, interprets game data (text lines, GMCP, telnet protocols), and acts on it through a plugin system with a full automation DSL.

**Core value:** A reliable, extensible proxy with a plugin architecture that enables game automation — from simple state tracking to complex combat systems — without being limited by client-side performance or language constraints.

v1.0 delivered the complete proxy core: from raw TCP byte forwarding through a full behavior tree SDK. The proxy accepts telnet clients, connects to MUD servers, negotiates telnet protocols including MCCP2 compression and GMCP, and processes all bidirectional data through a plugin framework providing regex triggers, multi-line chains, aliases, timers, PubSub events, file-watching hot reload, command queuing, and a behavior tree engine with an Elixir DSL for writing combat routes.

The core is MUD-agnostic and client-agnostic; game-specific logic lives entirely in plugins.

## 2. Architecture & Technical Decisions

- **Elixir/OTP as the platform** — Process isolation, hot code reload, ETS, and pattern matching each solve a hard proxy problem natively. No external libraries were needed for the hardest parts (lock-free shared state, plugin crash isolation, PubSub, live reload).
- **Ranch for the client-facing TCP listener** — Supervision, backpressure, and connection limits handled correctly rather than hand-rolling an acceptor loop. (Phase 1)
- **Custom telnet/GMCP parsers (~300 LOC each)** — No production-quality MUD-specific telnet library exists for Elixir. The parser is a pure-function FSM; MCCP2 zlib state lives inside the IAC FSM because compression activates mid-packet, immediately after `SB MCCP2 SE`. (Phase 2)
- **Registry-based PubSub over Phoenix.PubSub** — Single-node proxy needs no distributed pub/sub; Elixir's stdlib Registry with duplicate keys suffices. Seven `:eclipse_*` lifecycle topics are reserved for the framework. (Phase 7)
- **Bare-macro DSL with the `oc_` prefix** — Trigger/chain decorators (`oc_match`, `oc_then`, `oc_cancel_on`, …) use `__CALLER__.line` capture; the `oc_` bigram prefix prevents shadowing `Kernel` functions when imported into plugin modules. `__on_definition__` was a dead end (it doesn't carry attribute metadata). (Phase 6)
- **GMCP-only proxy command interception** — The text-prefix `#eclipse` command channel was removed entirely; client/proxy control flows through GMCP packages for a cleaner boundary. (Phase 6)
- **In-process trigger dispatch on the hot path** — The per-segment middleware/trigger chain runs inside the connection process with no GenServer hop; trigger state is read from direction-tagged ETS buckets. (Phases 5–6)
- **Pure-function BT engine** — `Engine.tick/3` is pure, deterministic, and gas-limited; no GenServer in the tick path. `Eclipse.BT.Loop` (a plain GenServer, deliberately not an `Eclipse.Plugin`, to avoid hot-reload conflicts) drives prompt-triggered ticks. (Phase 9)
- **Phase 9 ships the SDK only** — Game-specific state providers (balance/eq, vitals, afflictions, limb damage) belong to the game-integration milestone; Eclipse ships contracts. (Phase 9)
- **No-backwards-compatibility rule** — With no off-tree plugins before v1.0, APIs broke cleanly when needed (`@trigger` → bare macros) and Phase 6.4 audited and removed all shims, enforced by a regression grep gate.
- **toml_elixir v3.1.0 for profiles** — OTP 28 compatible, zero transitive deps; TOML chosen over YAML/JSON for human-edited config. (Phase 4)

## 3. Phases Delivered

| Phase | Name | Status | One-Liner |
|-------|------|--------|-----------|
| 1 | TCP Proxy Foundation | ✅ Complete | Ranch listener + ConnectionHandler with raw bidirectional forwarding, verified live E2E |
| 1.1 | CI Pipeline (inserted) | ✅ Complete | GitHub Actions enforcing tests, format, Credo, Dialyzer on every PR |
| 2 | Telnet Protocol Layer | ✅ Complete | Option negotiation, MCCP2 mid-packet decompression, GMCP parsing, prompt-boundary line splitting |
| 3 | Plugin Framework | ✅ Complete | OTP-supervised plugins with crash isolation, lifecycle, and dependency ordering |
| 4 | Configuration & Profiles | ✅ Complete | TOML profiles, ETS shared state, character profiles, persistent storage |
| 5 (+5.1–5.3) | Stream Processing Pipelines | ✅ Complete | Dual-direction middleware pipelines; fan-out rearchitecture; trigger registry; correctness closure |
| 6 | Triggers, Aliases & Pattern Matching | ✅ Complete | `oc_match`/`oc_then` DSL, multi-line chains, aliases, bidirectional dispatcher over 6 ETS buckets |
| 6.1 | Long-running chain controls (inserted) | ✅ Complete | `oc_cancel_on`, absolute/idle timeouts, `{:chain_cancelled, ...}` contract |
| 6.2 | Trigger enable/disable + one-shot effects (inserted) | ✅ Complete | Runtime toggles, `:gag_once`/`:replace_once`, `enabled: false` spec-opt |
| 6.3 | Chain cancellation decorator (inserted) | ✅ Complete | `oc_on_cancelled` handlers co-located with chain declarations |
| 6.4 | Back-compat audit & removal (inserted) | ✅ Complete | All shims/stale surface removed; teardown grep gate added |
| 7 | Events, Timers & Hot Reload | ✅ Complete | Registry PubSub (7 lifecycle topics), Timers GenServer, FileWatcher hot reload |
| 8 | Client Transport & Command Queuing | ✅ Complete | CommandQueue: 14 queue types, echo-sentinel 3-state FSM, completion events |
| 9 | Combat Intelligence | ✅ Complete | BT SDK: pure tick engine, 10 node types, `use Eclipse.BT.Route` DSL, `BT.Loop` GenServer |

17 phase entries total (9 top-level + 8 inserted sub-phases), ~60 plans, 58 days.

## 4. Requirements Coverage

**50/50 requirements satisfied** per REQUIREMENTS.md traceability and the milestone audit (2026-06-09).

- ✅ NET-01..10 — Full telnet proxy stack (TCP, negotiation, MCCP2, GMCP, line splitting, ANSI)
- ✅ PLG-01..11 — Plugin framework, config, ETS shared state, hot reload, PubSub
- ✅ STR-01..09, STR-11 — Stream pipelines, triggers, aliases, chains
- ✅ TMR-01..03 — Timers, prompt evaluation loop
- ✅ CMB-01..08 — CommandQueue + BT SDK
- ✅ CLI-01..03 — Transport behaviour, lifecycle, inject/2
- ✅ PER-01..04 — Latency, crash isolation, lock-free ETS reads
- ⚠️ STR-10 (Highlighter) — Descoped: Mudlet handles client-side highlighting
- ⏭️ CMB-09..11 (recording, replay, divergence detection) — Deferred to v2.0

**Audit verdict:** `gaps_found` under strict rules — 6 of 17 phases lack VERIFICATION.md documents (process/documentation gaps, no functional defects). All requirements have SUMMARY-file evidence; cross-phase integration check found 7/7 connections wired with one orphaned-event warning (`:aetolia_queue_complete` published with no subscriber — harmless, available to future plugins).

## 5. Key Decisions Log

| Decision | Phase | Rationale |
|----------|-------|-----------|
| Elixir/OTP over alternatives | kickoff | Supervision trees, hot reload, process isolation, ETS — all four needed simultaneously |
| Ranch acceptor pool | 1 | Proven supervision/backpressure; don't hand-roll |
| Custom telnet/GMCP parsers | 2 | No viable MUD-aware library; pure-function FSM is testable |
| zlib state inside IAC FSM | 2 | MCCP2 activates mid-packet; parser state and compression state are inseparable |
| Registry PubSub, no Phoenix.PubSub | 7 | Single-node; stdlib suffices |
| `@trigger` removed for bare macros | 6 | `__on_definition__` can't carry attribute metadata; `__CALLER__.line` can |
| GMCP-only proxy commands | 6 | Cleaner boundary than text-prefix interception |
| Bidirectional dispatcher, no back-compat shim | 6 | No off-tree plugins exist pre-v1.0; clean break is cheaper |
| Pure BT engine, gas-limited tick | 9 | Deterministic, testable, no GenServer on the tick path |
| BT.Loop as plain GenServer | 9 | Avoids hot-reload conflicts with PluginManager |
| SDK/game split at Phase 9 | 9 | Eclipse ships contracts; game state tracking is a later milestone |
| No JSON route definitions | 9 | Elixir DSL + hot reload covers the data-driven need; no second syntax |

## 6. Tech Debt & Deferred Items

**Tech debt:**
- Test coverage capped at 84% — `Eclipse.Plugin` macro CompileError paths are untestable via `:cover` (backlog 999.1: extract Plugin.Parser)
- FileWatcher hot reload is `:dev`-only; production reload requires a manual `Eclipse.Reload.reload/1` call (target: v2.0)
- Config persist flow (`handle_client_command` → `persist/3`) has no game plugin exercising it end-to-end yet (SC-3 partial, Phase 4)
- 6 phases shipped without VERIFICATION.md (01, 01.1, 02, 05.3, 06.2, 09) — documentation trail closed retroactively by the milestone audit

**Deferred:**
- CMB-09..11: session recording, log replay through the route engine, divergence detection → v2.0 Developer Tooling
- Game-specific StateProviders (balance/eq, vitals, afflictions, limb damage), full game plugin suite, `Core.Wrapper` node, BT cooldown decorator → v3.0

**Process lessons (from RETROSPECTIVE.md):**
- Create VERIFICATION.md as a stub at phase start, not retroactively
- Architecture-heavy phases benefit from a spec phase before planning (Phase 5 split into three sub-phases mid-execution; Phase 6.1 went through 3 same-day scope iterations)
- Wave 0 RED → GREEN → VERIFY TDD cycle prevented regressions and made plan contracts visible up front

## 7. Getting Started

- **Run the proxy:** `iex -S mix` — Ranch listens for the client; point Mudlet at the proxy, which connects onward to the MUD server
- **Run tests:** `mix test` (807 tests; property tests cover the telnet parser); `mix format --check-formatted`, `mix credo`, `mix dialyzer` run in CI
- **Key directories:**
  - `lib/eclipse/` — core: `connection_handler.ex` (per-connection process, hot path), `telnet_parser.ex` (IAC FSM + MCCP2), `gmcp_parser.ex`, `line_buffer.ex`
  - `lib/eclipse/middleware/` — trigger dispatcher, chain runner
  - `lib/eclipse/bt/` — behavior tree SDK (engine, nodes, route DSL, loop)
  - `lib/eclipse/plugins/` — built-in plugins (`command_queue.ex`, `ping.ex`, `core/target.ex`)
  - `test/` — mirrors lib/ structure; DSL-macro tests under `test/eclipse/plugin/`
- **Where to look first:** `Eclipse.ConnectionHandler` for the data path; `Eclipse.Plugin` for the plugin behaviour + DSL macros; `CLAUDE.md` for load-bearing invariants (supervision order, ETS write ordering, hot-path rules)
- **Write a plugin:** `use Eclipse.Plugin`, decorate handlers with `oc_match`/`oc_then`, subscribe to events with `Events.subscribe`; drop the file in the watched plugin directory for hot reload in dev

---

## Stats

- **Timeline:** 2026-04-12 → 2026-06-09 (58 days)
- **Phases:** 17 / 17 complete (9 top-level + 8 inserted)
- **Plans:** ~60
- **Commits on main:** 27 (squash-merge PR flow; plan branches carry the full per-plan history)
- **Codebase at close:** 138 files, ~38,100 lines added — ~14,400 LOC `lib/`, ~19,100 LOC `test/`
- **Tests:** 807 / 0 failures, 84% coverage
- **Contributors:** Jacob Haines
