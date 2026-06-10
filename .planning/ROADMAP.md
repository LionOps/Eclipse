# Roadmap: Eclipse

## Milestones

- ✅ **v1.0 Proxy Core** — Phases 1–9 (shipped 2026-06-09) — [archive](milestones/v1.0-ROADMAP.md)
- 🚧 **v2.0 Developer Tooling** — Phases 10+ (planned)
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

### 🚧 v2.0 Developer Tooling (Planned)

Milestone to be planned via `/gsd-new-milestone`. Seed topics:
- Log Capture & Replay (CMB-09..11 from v1.0 requirements)
- Game data → Elixir conversion layer

### 📋 v3.0 Aetolian Implementation (Planned)

Milestone to be planned via `/gsd-new-milestone`. Seed topics:
- Aetolia StateProvider implementations (balance/eq, vitals, afflictions, limb damage)
- Full Aetolia-specific plugin suite
- `Eclipse.Plugins.Core.Wrapper` node type (deferred from Phase 9)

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
