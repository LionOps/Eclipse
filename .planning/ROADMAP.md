# Roadmap: Eclipse

## Overview

Eclipse is built in ten phases that move from raw TCP byte forwarding up through a full combat intelligence system. The first two phases establish the proxy as a working telnet intermediary. Phases 3-4 add the plugin framework and configuration/persistence layer. Phases 5-6 build the stream processing pipelines and pattern matching engine. Phase 7 adds the event system, timers, and hot-reload capability. Phase 8 introduces client transport protocols and command queuing. The final two phases deliver combat intelligence (probabilistic tracking, behavior trees, DSL routes) and log capture/replay with divergence detection.

## Phases

- [x] **Phase 1: TCP Proxy Foundation** — Bare TCP proxy that accepts a client, connects to a server, and forwards bytes bidirectionally
- [x] **Phase 1.1: CI Pipeline (INSERTED)** — GitHub Actions CI: test coverage, formatter, Credo, Dialyzer
- [x] **Phase 2: Telnet Protocol Layer** — Telnet option negotiation, MCCP2 decompression, GMCP parsing, line splitting, and ANSI handling
- [x] **Phase 3: Plugin Framework** — OTP-supervised plugin processes with crash isolation, lifecycle management, and dependency ordering
- [x] **Phase 4: Configuration & Profiles** — Per-plugin config, character profiles, ETS shared state, and persistent storage
- [x] **Phase 5: Stream Processing Pipelines** — Dual-direction processing pipelines with priority ordering and copy-on-write safety (sub-phases 5.1 fan-out rearchitecture, 5.2 middleware/trigger registry, 5.3 correctness defects all complete)
- [x] **Phase 6: Triggers, Aliases & Pattern Matching** — Regex triggers, aliases, proxy commands, multi-line chains, named patterns, and highlighter
- [ ] **Phase 6.1: Long-running chain controls (INSERTED, REPLAN)** — `cancel_on` bare-macro decorator + `timeout:` chain-root option for `reset_on_prompt: false` chains. The original match_n proposal was obsoleted by the prompt-as-flush change applied in PR 18; cancel_on + timeout: address the opposite case (chains that explicitly span prompts). Cursor ETS row reshape `{key, step_index, ctx}` → `{key, step_index, ctx, timer_ref}` is the largest single change; cancel_on rides on the same reshape so both features land in one cursor migration. NOTE: trigger DSL surface refinement (positional flags + do-block) and MatchContext step-keyed restructure were originally folded into 6.1 (briefly tagged "EXPANDED") but pulled forward as a PR 18 amendment (quick task `260505-itv-phase-6-1-dsl-amendment`) so the in-flight 6.0 review surface stays stable through merge — see STATE.md "Quick Tasks Completed" for amendment status.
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
- Highlighter / ANSI text styling pushed to backlog 999.x (Mudlet handles client-side highlighting; Eclipse focuses on the matching/expansion engine). Phase 6 SPEC scope = full the reference proxy decorator API minus `.hook` (`@match` / `@then` / `@then_maybe` + `repeating` / `multimatch` / `context`), `@alias`, `@pattern`, bidirectional `Eclipse.*` GMCP primitive (with `Eclipse.Ping`/`Eclipse.Pong` worked example), and removal of `@trigger` (Req. 9 — clean cutover).
**Plans**: 8 plans in 5 waves (Plan 04 was split into 04A and 04B per REVIEWS.md H-2 — within-wave serial dependency in Wave 2)

Plans:

**Wave 0** *(test scaffolds — must land first)*
- [x] 06-01-PLAN.md — Wave 0 test scaffolds (chain_dispatcher_test, eclipse_ping_test, pattern_macro_test, client_line_buffer_test, match_context_test) — RED stubs with @tag :skip + @describetag :skip

**Wave 1** *(blocked on Wave 0 completion — substrate carriers)*
- [x] 06-02-PLAN.md — Substrate carriers: Segment.terminator (D-07), Trigger.direction (D-05), %Eclipse.Chain{} struct (D-01), %Eclipse.MatchContext{} accumulator

**Wave 2** *(blocked on Wave 1 completion — 03 runs parallel; 04A → 04B serial within wave)*
- [x] 06-03-PLAN.md — Eclipse.LineBuffer client-direction mode (D-06): `\r?\n` splitting + per-segment terminator capture
- [x] 06-04A-PLAN.md — Bidirectional TriggerDispatcher REGISTRATION: 6 direction-tagged ETS buckets (D-04), all_for_source/2, register_chain/1, owners_index migration to {direction, source, id} (Project Assumption: no back-compat shim — clean shape change)
- [x] 06-04B-PLAN.md — Bidirectional TriggerDispatcher RUNTIME (depends_on [04A]): :eclipse_chain_cursors + :eclipse_chain_cursor_index tables (D-01), cursor advance machinery, length-1 fast path (D-03), conn monitors (D-02), 5-tuple notify with conn_pid (D-09), prompt-boundary cursor reset (Req. 5), explicit @then_maybe 3-case state machine per REVIEWS M-1

**Wave 3** *(blocked on Wave 2 completion — runs in parallel)*
- [x] 06-05-PLAN.md — Decorator macros: bare-macro `match` / `then` / `then_maybe` + `@alias` / `@pattern`; @trigger CompileError-on-use removal (Req. 9); arity-4 handle_info dispatch with %Eclipse.MatchContext{} captures; H-1 line-metadata via bare-macro `__CALLER__.line` capture (REPLACES the plan's `__on_definition__` mechanic — env.line empirically refers to the def, not the most-recent attribute write); L-2 named-group rejection error message; @pattern accepts both Regex and raw strings (strings required for nested `(?&name)`-bearing values because `~r/.../` sigil compiles eagerly); Phase 7's `@trigger` migration scope now EMPTY (orchestrator repo_specifics deferred fixture migration to Plan 05)
- [x] 06-06-PLAN.md — ConnectionHandler client-direction LineBuffer wiring + Eclipse.ConnectionHandler.inject/2 (D-10) + raw {:inject, ...} handle_info clauses (D-11) + client-direction TelnetParser→GmcpParser path (`process_client_events/2`) emitting `:gmcp source: :client` segments; M-4 Logger.debug for unknown client-direction events; L-3 cosmetic byte-accumulation note; L-4 encode_with_terminator/1 :line clause delegates to Segment.encode/1

**Wave 4** *(blocked on Wave 3 completion — built-in plugin + phase gate)*
- [x] 06-07-PLAN.md — Eclipse.Plugins.Ping built-in plugin (D-12); Application autoload prefix; ~~@trigger → @match migration in test/support/test_plugins.ex + test/eclipse/plugin_test.exs~~ (DONE in Plan 05 per orchestrator repo_specifics); STR-06 end-to-end @alias acceptance test (M-2 synchronous register invocation, no Process.sleep); full phase-gate validation (mix test 359/0/0 + dialyzer 10/10 clean + credo --strict baseline preserved + grep -rn '@trigger' returns 1 hit — the deliberate Req. 9 CompileError test). BLOCKER #3 manifest gate satisfied — connection_handler.ex NOT modified by Plan 07. Eclipse.Plugins.Ping autoloads via Application's plugin_list prefix in both test and production modes; Eclipse.Application.start/2's `unless plugin_list == []` guard removed (list always non-empty). 4 deviations auto-fixed (1 type-checker bug, 1 leftover :plan_05_pending skip, 2 false-positive dialyzer ignores). Phase 6 complete.

Cross-cutting constraints:
- D-06 client-direction LineBuffer with `:terminator` preservation — Plans 03 (the buffer) and 06 (ConnectionHandler wiring).
- D-07 nullable `:terminator` field on `%Segment{}` — Plans 02 (struct extension) and 03 (terminator-emitting buffer).
- D-08 NO new routing primitive (`Eclipse.*` GMCP IS regular `@match`) — Plans 05 (macro surface) and 06 (raw inject path).
- D-09 `conn_pid` on `{:trigger_match, ...}` envelope; handler arity-4 — Plan 04B (dispatcher emits 5-tuple) and Plan 05 (plugin macro consumes arity-4).
- D-12 built-in `Eclipse.Plugins.Ping` — Plans 06 (inject/2 primitive) and 07 (Ping module + autoload).


### Phase 6.1: Long-running chain controls (INSERTED, REPLAN)
**Goal**: Two new chain primitives that make `reset_on_prompt: false` chains safe to use in production: a `cancel_on` decorator that aborts the chain on an explicit cancellation line (no handler fire, cursor cleared), and a `timeout:` chain-root option that passively expires a cursor after N ms of no advance. Together they bound the lifetime of long-running chains (channeled actions, cross-prompt state machines) so a missed terminator can't leak cursors forever.
**Depends on**: Phase 6 (chain DSL substrate, cursor advance machinery) + the PR 18 amendment (quick task `260505-itv-phase-6-1-dsl-amendment`) which delivers the new positional-flag DSL surface and step-keyed `MatchContext` shape that 6.1's plans will build on.
**Inserted**: 2026-05-04, post-Phase-6 completion. **Replanned 2026-05-05** — original match_n scope obsoleted by the PR 18 prompt-as-flush change; new scope addresses the *opposite* problem (chains that explicitly opt out of prompt-flush). **Re-narrowed 2026-05-05 (later that day)** — DSL surface refinement and MatchContext step-keyed restructure were briefly folded into 6.1 then pulled forward as a PR 18 amendment so the in-flight 6.0 review surface stays stable through merge. 6.1 returns to its single-scope shape.

**Decisions**:
- `cancel_on {source, pattern}` — bare-macro decorator stacked above the chain's `def`, mirrors the shape of `match`/`then`/`then_maybe`. While the cursor is alive (any step ≥ 1), if a segment matches any `cancel_on` pattern, clear the cursor and drop the segment from the bucket walk. No handler call. Multiple `cancel_on` per chain compose as OR. If you also want side-effects on cancel, declare a separate length-1 chain for that line — keeps the success path single-purpose.
- `timeout: <ms>` — chain-root option on `match`. Stored on the `%Eclipse.Chain{}` skeleton; the dispatcher arms `Process.send_after(self(), {:cursor_timeout, key}, ms)` on cursor entry and re-arms on each advance. On firing, clear the cursor (same path as `cancel_on` — no handler call). Default `nil` (no timeout). Recommended for `reset_on_prompt: false` chains and GMCP-rooted chains where prompt-flush isn't available.
- Cursor ETS row reshape: `{key, step_index, ctx}` → `{key, step_index, ctx, timer_ref}`. The reshape is the largest single change; it touches every cursor read/write site in `Eclipse.Middleware.TriggerDispatcher`. cancel_on rides on the same reshape (uses the timer_ref slot only when timeout is set) so both features land in one cursor migration.
- Conditional chains: `cancel_on` and `timeout:` clear the cursor without invoking the synchronous resolver path (same rule as prompt-flush — `:conditional` chains never fire from non-terminator events).

**Plans**: TBD — planning to follow via `/gsd-spec-phase 6.1` → `/gsd-discuss-phase 6.1` → `/gsd-plan-phase 6.1`.

**UAT regression targets**:
1. Channeled-action chain with `reset_on_prompt: false` + `cancel_on` for the interrupt line: confirm cursor clears + no handler fire when the cancel line arrives.
2. Same chain with a 30s `timeout:`: confirm cursor clears + no handler fire after the deadline elapses with no advance.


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
