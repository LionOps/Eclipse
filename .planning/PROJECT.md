# Project: Eclipse

**Last updated:** 2026-06-09 after v1.0 milestone

## What This Is

A production-quality Elixir/OTP MUD proxy that sits between a telnet client (Mudlet) and a MUD server (Aetolia). It intercepts bidirectional communication streams, interprets game data (text lines, GMCP, telnet protocols), and acts on it through a plugin system with a full automation DSL.

## Core Value

A reliable, extensible proxy with a plugin architecture that enables game automation — from simple state tracking to complex combat systems — without being limited by client-side performance or language constraints.

## Current State

**Version:** v1.0 (shipped 2026-06-09)
**Codebase:** ~14,400 LOC lib/ · ~19,100 LOC test/ · 807 tests / 0 failures
**Coverage:** 84% (cap from macro CompileError paths — see backlog 999.1)

### Shipped (v1.0)

- Full telnet proxy stack: MCCP2, GMCP, telnet negotiation, line splitting
- Plugin framework: OTP supervision, crash isolation, TOML profiles, ETS shared state, hot reload
- Trigger/alias/chain DSL: `oc_match`/`oc_then`/`oc_then_maybe`, multi-line chains, cancellation, enable/disable, one-shot effects
- PubSub event system, Timers GenServer, file-watching hot reload
- CommandQueue plugin: echo-sentinel tracking, 14 queue types, 3-state FSM
- BT SDK: pure tick engine, 10 node types, `use Eclipse.BT.Route` DSL, `Eclipse.BT.Loop` GenServer

### Not Yet Shipped

- Aetolia-specific StateProvider implementations (balance/eq, vitals, afflictions, limb damage) — Milestone 3
- Log capture & replay — Milestone 2
- Coverage ≥ 90% — backlog 999.1

## Requirements

### Validated (v1.0)

- ✓ NET-01..10 — Full telnet proxy stack — v1.0
- ✓ PLG-01..11 — Plugin framework, config, ETS, hot reload, PubSub — v1.0
- ✓ STR-01..11 — Stream pipelines, triggers, aliases, chains — v1.0 (STR-10 descoped)
- ✓ TMR-01..03 — Timers, prompt eval loop — v1.0
- ✓ CMB-01..08 — CommandQueue + BT SDK — v1.0
- ✓ CLI-01..03 — Transport behaviour, lifecycle, inject/2 — v1.0
- ✓ PER-01..04 — Latency, crash isolation, lock-free ETS — v1.0

### Active (next milestones)

- [ ] CMB-09: Combat session recording — Milestone 2
- [ ] CMB-10: Log replay through route engine — Milestone 2
- [ ] CMB-11: Divergence detection — Milestone 2
- [ ] Aetolia state tracking (balance/eq, vitals, afflictions, limb damage) — Milestone 3
- [ ] Full Aetolia plugin suite — Milestone 3

### Out of Scope

- STR-10 (Highlighter) — Mudlet handles client-side highlighting; Eclipse focuses on matching/expansion
- JSON route definitions — Elixir DSL + hot reload satisfies both needs; no second syntax warranted
- Phoenix/web dashboard — not a web application
- Distributed PubSub — single-node proxy; Registry suffices

## Key Decisions

| Decision | Outcome | Notes |
|----------|---------|-------|
| Elixir/OTP | ✓ Good | Process isolation, hot reload, ETS, pattern matching all solved hard proxy problems natively |
| Ranch over hand-rolled acceptor | ✓ Good | Supervision, backpressure, connection limits handled correctly |
| Registry-based PubSub | ✓ Good | No external dep needed for single-node |
| Custom telnet/GMCP parsers | ✓ Good | No MUD-specific library exists; ~300 LOC each |
| GMCP-only proxy commands | ✓ Good | Text-prefix `#eclipse` removed; cleaner client/proxy boundary |
| Bare-macro DSL (`oc_match` etc.) | ✓ Good | `__CALLER__.line` capture works; `__on_definition__` does not carry attribute metadata |
| BT Loop as plain GenServer | ✓ Good | Avoids hot-reload conflicts with PluginManager |
| Phase 9 = SDK only | ✓ Good | Eclipse ships contracts; Aetolia state tracking belongs in game-specific Milestone 3 |
| toml_elixir v3.1.0 | ✓ Good | OTP 28 compatible, zero transitive deps |
