# Project Retrospective

*A living document updated after each milestone. Lessons feed forward into future planning.*

---

## Milestone: v1.0 — Proxy Core

**Shipped:** 2026-06-09
**Phases:** 17 entries (9 top-level + 8 inserted sub-phases) | **Plans:** ~60 | **Timeline:** 58 days

### What Was Built

- **TCP proxy + CI** — Ranch listener, bidirectional telnet forwarding, GitHub Actions (Dialyzer, Credo, coverage)
- **Telnet protocol layer** — MCCP2 mid-packet decompression, GMCP parse/forward, telnet option negotiation, EOR/GA prompt detection
- **Plugin framework + config** — DynamicSupervisor-managed plugins, crash isolation, TOML profiles, ETS shared state, dependency ordering
- **Stream processing + trigger DSL** — dual-direction middleware; `oc_match`/`oc_then`/`oc_then_maybe`; multi-line chains; `oc_cancel_on`/timeouts; enable/disable toggles; one-shot effects; cancellation decorators; back-compat audit
- **Events, timers, hot reload** — Registry-based PubSub (7 `:eclipse_*` topics), Timers GenServer, FileWatcher hot reload
- **CommandQueue + BT SDK** — echo-sentinel CommandQueue (14 queue types, 3-state FSM); `Eclipse.BT` (pure tick engine, 10 node types, `use Eclipse.BT.Route` DSL, `BT.Loop` GenServer with prompt-driven tick)

### What Worked

- **Elixir/OTP primitives solved every hard problem natively.** ETS for lock-free shared state, `:code.load_binary/3` for hot reload, DynamicSupervisor for plugin isolation, Registry for PubSub — no external libraries needed for the hardest parts.
- **Wave 0 RED → GREEN → VERIFICATION TDD cycle** gave clear per-plan gates and prevented regressions. The RED commit as the first commit of each plan made the contract visible before any implementation.
- **No-backwards-compatibility rule** enabled clean API decisions. Broke the DSL surface cleanly when needed (e.g., `@trigger` → bare-macro, `cancel_on` → `oc_cancel_on`) without shims.
- **Plan branches with SUMMARY files** preserved context across sessions. Each plan's SUMMARY became the authoritative record of what was built, deviations taken, and decisions made.
- **Phase 9 scope discipline.** Deciding "BT SDK only, Aetolia state tracking is Milestone 3" kept the phase focused and shippable. The SDK/implementation split was the right boundary.

### What Was Inefficient

- **Phase 5 required mid-execution re-architecture.** The pipeline architecture wasn't fully specified before Phase 5 started, requiring it to expand into three sub-phases (5.1 fan-out, 5.2 middleware/trigger registry, 5.3 correctness defects). A spec phase on pipeline architecture before Phase 5 would have surfaced this earlier.
- **Phase 6.1 went through 3 scope iterations in one day.** The scope was defined, then obsoleted by a same-day Phase 6 PR change (prompt-as-flush), then re-specced as cancel_on + timeouts. Better: validate the Phase 6.1 spec against the current Phase 6 branch before committing to the scope.
- **PR 19 (Phase 6, Plan 4B) generated 8 quick tasks.** A large, multi-architecture plan produced a large review surface. Could have been split at the 04A/04B boundary into two separate PRs — the boundary was clean enough.
- **6 phases shipped without VERIFICATION.md files.** Early phases (01, 01.1, 02) and several inserted sub-phases (05.3, 06.2, 09) were executed before the VERIFICATION workflow was established or while on tight timelines. Retroactive auditing was required. Fix: create a stub VERIFICATION.md at phase start, fill it at phase end.
- **`__on_definition__` dead-end cost time.** The Phase 6 Plan 05 planner spec'd `__on_definition__/6` as the decorator line-tracking mechanism. It doesn't work for attribute metadata. The bare-macro `__CALLER__.line` form was the correct solution, found after plan execution started.

### Patterns Established

- **`oc_` bigram prefix** for DSL macros that risk shadowing Kernel (e.g., `oc_then`, `oc_cancel_on`, `oc_match`). Set before the first macro ships; cheaper to establish early.
- **Decorators adjacent to their target** — no blank line between `oc_match`/`Events.subscribe` and the function they decorate.
- **`@doc false` + public `def`** for test-callable internal helpers (vs `defp` + `{:nowarn_unused_function, ...}` which doesn't suppress warnings under `--warnings-as-errors`).
- **`@compile_env Mix.env()`** module attribute to bake build-time environment into BEAM — avoids runtime `Mix` calls in production releases.
- **`:sys.replace_state/3`** for testing code paths that synchronous GenServer callbacks make naturally unreachable from message injection.
- **Source-override at the parsing boundary** — override segment source unconditionally after parse (`%{seg | source: :client}`) as both a security mitigation and correctness contract.
- **Supervision order as a load-bearing invariant** — `PluginManager` before `TriggerDispatcher` (ETS heir wiring); documented in CLAUDE.md invariants.

### Key Lessons

1. **Elixir `__on_definition__/6` does not carry module attribute metadata per-def.** The `env.line` refers to the `def`, not the most-recent attribute write. Bare-macro `__CALLER__.line` is the correct form for decorator-style line capture.
2. **When a follow-up phase would invalidate the in-flight phase's code surface, fold the change in as a quick task.** Letting throwaway code reach PR review wastes review economics and creates stacked PRs.
3. **The `oc_` naming collision is invisible until the first `import` conflict.** Establish the prefix convention before the first macro ships.
4. **VERIFICATION.md should be created as a stub at phase start, not retroactively.** Phases without VERIFICATION artifacts require a separate audit pass to close — expensive at milestone end.
5. **Architecture phases (pipelines, bidirectional transport) benefit from a spec phase before the plan phase.** The two largest mid-execution re-architectures (Phase 5, Phase 6.1) both happened because the architecture was specced at planning time on assumptions that broke during execution.

### Cost Observations

- Sessions: multiple across 58 days; no precise session count tracked
- Notable: Phase 6 (8 plans + 4 inserted sub-phases) was ~40% of total milestone effort; trigger/chain DSL is the most complex surface

---

## Cross-Milestone Trends

### Process Evolution

| Milestone | Phases | Plans | Key Change |
|-----------|--------|-------|------------|
| v1.0 | 17 | ~60 | Established Wave 0 RED/GREEN/VERIFY TDD cycle; `oc_` DSL convention; plan-branch SUMMARY workflow |

### Cumulative Quality

| Milestone | Tests | Coverage | LOC (lib) |
|-----------|-------|----------|-----------|
| v1.0 | 807 | 84% | ~14,400 |

### Top Lessons (Verified Across Milestones)

1. **Elixir/OTP stdlib covers every hard proxy problem without external deps.** Do not reach for libraries before checking stdlib.
2. **No-backwards-compatibility rule pays dividends.** Clean breaks during active development cost less than shims.
3. **VERIFICATION artifacts must be created at phase start.** Retroactive audits are expensive.
