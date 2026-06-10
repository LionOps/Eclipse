# Milestones: Eclipse

## v1.0 — Proxy Core

**Shipped:** 2026-06-09
**Phases:** 1–9 (17 phase entries including 6 inserted sub-phases)
**Plans:** ~60 plans
**Timeline:** 58 days (2026-04-12 → 2026-06-09)
**Codebase:** ~14,400 LOC lib/ · ~19,100 LOC test/ · 807 tests / 0 failures

### Delivered

A complete, production-quality MUD proxy core. The proxy accepts telnet clients (Mudlet), connects to MUD servers (Aetolia), negotiates telnet protocols including MCCP2 compression and GMCP, and processes all bidirectional data through a plugin framework with the full Eclipse DSL surface.

1. **TCP proxy foundation + CI** — Ranch listener, bidirectional forwarding, GitHub Actions CI (Dialyzer, Credo, test coverage)
2. **Telnet protocol layer** — MCCP2 mid-packet decompression, GMCP parsing/forwarding, telnet option negotiation, line splitting with EOR/GA prompt detection
3. **Plugin framework + config** — DynamicSupervisor-managed plugins, crash isolation, TOML profiles, ETS shared state, dependency ordering
4. **Stream processing + full trigger DSL** — dual-direction middleware pipelines; `oc_match`/`oc_then`/`oc_then_maybe` decorator DSL; multi-line chains; long-running chains with `oc_cancel_on`/timeouts; enable/disable toggles; one-shot effects; cancellation decorators; back-compat audit
5. **Events, timers, hot reload** — Registry-based PubSub (7 `:eclipse_*` topics), Timers GenServer, file-watching hot reload via FileSystem
6. **CommandQueue + BT SDK** — echo-sentinel CommandQueue (14 queue types, 3-state FSM, PubSub completion events); `Eclipse.BT` SDK (pure tick engine, 10 node types, `use Eclipse.BT.Route` DSL, `Eclipse.BT.Loop` GenServer with prompt-driven tick and runtime override API)

### Archive

- [v1.0-ROADMAP.md](milestones/v1.0-ROADMAP.md) — full phase details
- [v1.0-REQUIREMENTS.md](milestones/v1.0-REQUIREMENTS.md) — 50/50 requirements complete; CMB-09..11 deferred to Milestone 2
- [v1.0-MILESTONE-AUDIT.md](milestones/v1.0-MILESTONE-AUDIT.md) — audit report; `gaps_found` (documentation gaps acknowledged)

### Known Deferred Items at Close

- Quick task `260506-1ix` status field was `[unknown]` in audit tooling — task is complete (commit `dfe4f5b`, 2026-05-06); frontmatter fixed post-close
- **Audit gaps acknowledged (tech debt):** 6 phases (01, 01.1, 02, 05.3, 06.2, 09) shipped without VERIFICATION.md files — documentation/process gaps only; all 50 requirements delivered, 807 tests pass, E2E confirmed
- Coverage capped at 84% — macro CompileError paths untestable via `:cover` (see backlog 999.1)
- Aetolia-specific StateProvider implementations deferred to Milestone 3
