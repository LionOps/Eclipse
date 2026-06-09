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
- [x] **Phase 6.1: Long-running chain controls (INSERTED, REPLAN)** — `cancel_on` bare-macro decorator + `timeout:` chain-root option for `reset_on_prompt: false` chains. The original match_n proposal was obsoleted by the prompt-as-flush change applied in PR 18; cancel_on + timeout: address the opposite case (chains that explicitly span prompts). Cursor ETS row reshape `{key, step_index, ctx}` → `{key, step_index, ctx, timer_ref}` is the largest single change; cancel_on rides on the same reshape so both features land in one cursor migration. NOTE: trigger DSL surface refinement (positional flags + do-block) and MatchContext step-keyed restructure were originally folded into 6.1 (briefly tagged "EXPANDED") but pulled forward as a PR 18 amendment (quick task `260505-itv-phase-6-1-dsl-amendment`) so the in-flight 6.0 review surface stays stable through merge — see STATE.md "Quick Tasks Completed" for amendment status.
- [x] **Phase 6.2: Trigger enable/disable + one-shot effects (INSERTED)** — Four-piece runtime control surface for triggers/chains: (1) `Eclipse.Triggers.enable/1,2` + `disable/1,2` + `_all` variants for lifecycle on/off without unregistering; (2) `enabled: false` spec-opt on `oc_match` so combat-only triggers can be declared in place and toggled from lifecycle handlers; (3) `Eclipse.Triggers.gag_once/1,2` + `:gag_once` effect kind for one-shot suppression of the next match (covers the "gag the response from a background query" use case); (4) `Eclipse.Triggers.replace_once/2,3` + `:replace_once` effect kind for one-shot edits. One-shot effects auto-revert to the declared effect on first match via a new `original_effect` field on `%Eclipse.Trigger{}`; declarative `oc_match SPEC, :gag_once | :replace_once` raises CompileError (one-shot effects are runtime-only by definition). (completed 2026-05-20)
- [x] **Phase 6.3: Chain cancellation handler decorator (INSERTED, PROPOSED)** — `on_chain_cancelled do ... end` bare-macro decorator that pairs with a chain `def` and compiles to `handle_info({:chain_cancelled, id, reason}, state)` clauses, co-locating cancellation handling with the chain declaration for all three reasons (`:cancel_on` / `:absolute_timeout` / `:idle_timeout`). Optional module-level `on_chain_cancelled_default` covers cross-cutting policy (logging, telemetry). Pure DSL ergonomics — no runtime change, no new struct fields, no cursor reshape. SPEC Req. 10 default no-op stays intact for plugins that opt out. (completed 2026-05-26)
- [x] **Phase 6.4: Back-compat audit and removal (INSERTED)** — Per the no-backwards-compatibility-through-milestone-1 assumption, audit Phases 1–5.3 for shims, dual-shape APIs, polymorphic helpers, deprecated branches, transitional struct fields, and legacy test fixtures; rip out or document. Scheduled between Phase 6 and Phase 7 so the audit completes before Phase 7 adds new surface area (PubSub event system, timer scheduling, hot reload) that would otherwise compound the back-compat surface to sweep. (completed 2026-05-28)
- [x] **Phase 7: Events, Timers & Hot Reload** — PubSub event system, timer-based scheduling, prompt evaluation loop, and live code reloading (completed 2026-06-01)
- [x] **Phase 8: Client Transport & Command Queuing** — Pluggable client transport protocols and game command queue management (completed 2026-06-02)
- [x] **Phase 9: Combat Intelligence** — Probabilistic state tracking, behavior tree engine, Elixir DSL routes, and runtime overrides (completed 2026-06-06)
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

### Phase 06.4: Back-compat audit and removal (INSERTED)

**Goal:** Audit lib/ and test/ for back-compat surface (shims, dual-shape APIs, polymorphic helpers, deprecated branches, transitional struct fields, stale historical comments, CompileError migration gates, retired-attribute doc references) AND stale code (tools-flagged dead branches, always-true guards, orphan helpers, stale dialyzer ignores, commented-out blocks), rip the cruft, document survivors with `Why kept:` rationale, and add a grep-based regression gate that fails on reintroduction. No backward-compat preservation per the no-off-tree-plugin rule.
**Requirements**: SPEC-Req-1 (audit report) · SPEC-Req-2 (CompileError gate removal) · SPEC-Req-3 (phase-tag comment reframe) · SPEC-Req-4 (stale-prose removal) · SPEC-Req-5 (retired-attribute doc cleanup) · SPEC-Req-6 (regression-gate extension) · SPEC-Req-7 (shim/dual-shape disposition) · SPEC-Req-8 (stale-code sweep, tools-flagged + heuristic)
**Depends on:** Phase 6
**Plans:** 10/9 plans complete

Plans:

**Wave 1** *(Pass 1 audit — must land before any source edits)*

- [x] 06.4-01-PLAN.md — Pass-1 audit + initial SUMMARY.md draft: tool baselines (xref, dialyzer, credo, compile, test count), decision-ID baseline (299), grep enumerations, per-finding row classification across all 6 SPEC-mandated sections (commit: `docs(06.4): SUMMARY.md initial audit findings`)

**Wave 2** *(blocked on 06.4-01 — sweep commit #1, SPEC §Constraints commit order)*

- [x] 06.4-02-PLAN.md — SPEC Req. 2: remove `@trigger` / `@eclipse_alias` CompileError gates from `lib/eclipse/plugin.ex` + 3 regression tests across `test/eclipse/plugin_test.exs` and `test/eclipse/pattern_macro_test.exs` (commit `c648797`: `feat(06.4): remove @trigger / @eclipse_alias CompileError migration gates`; test count 607 → 604)

**Wave 3** *(blocked on 06.4-02 — sweep commit #2; serialized because of plugin.ex file overlap)*

- [x] 06.4-03-PLAN.md — SPEC Req. 4: reframe stale-prose phrases (`legacy 5.2 callers`, `preserves backward compatibility`, `back-compat`, `Phase N.M will`, `5.2 behavior verbatim`, `5.2 three-table layout REPLACES`, `legacy {:replace, ...}`, `without back-compat shims`) per D-02 default; catch-all `handle_info(_msg, state)` def preserved per D-03 (commit `66006f9`: `chore(06.4): reframe stale-prose to present-tense behavioral description`; 9 rows handled — 7 reframe + 2 rip — across 6 files; test count unchanged at 604; decision-ID baseline 299 preserved; `Plan 04A` token preserved per BLOCKER-4)

**Wave 4** *(blocked on 06.4-03 — sweep commit #3; largest mass-edit)*

- [x] 06.4-04-PLAN.md — SPEC Req. 3: drop `# Phase N.M` framing from inline comments AND moduledoc/@doc string literals across 45 files (18 lib + 27 test — manifest expanded +20 vs plan's 25 enumeration per Rule 2; SPEC §AC #4 demands exhaustive 0-hit grep gate) per D-04; preserved every `D-NN` / `T-NN-NN-NN` / `HI-NN` / `WR-NN` / `M-NN` / `IN-NN` / `BL-NN` / `CR-NN` cross-ref verbatim; decision-ID baseline of 299 round-trips (set diff empty across 70 unique tokens); `Plan NN-NN` references preserved per BLOCKER-4 (commit `e80093f`: `chore(06.4): drop "# Phase N.M" framing from lib/ and test/ comments`; test count unchanged at 604)

**Wave 5** *(blocked on 06.4-04 — sweep commit #4)*

- [x] 06.4-05-PLAN.md — SPEC Req. 5: reframe `@trigger` / `@eclipse_alias` / `@eclipse_pipelines` / `@eclipse_priority` references in moduledoc, @doc, inline comments, test fixture preambles, and test names; preserve `@trigger_tables` identifier; delete obsolete `pattern_macro_test.exs:551-556` (asserts CompileError no longer raised) (commit: `chore(06.4): reframe retired-attribute references in doc-strings and fixture preambles`)

**Wave 6** *(blocked on 06.4-05 — sweep commit #5)*

- [x] 06.4-06-PLAN.md — SPEC Req. 8 (rip items): remove structurally-dead `else nil` branch from `lib/eclipse/plugin_manager.ex:794-820` per D-03 + author's own annotation; preserve `middleware_priority/1` `else 100` branch + catch-all `handle_info(_msg, state)` per D-03 `keep` (commit: `refactor(06.4): remove tools-flagged + heuristic stale code (Req. 8 rip items)`)

**Wave 7** *(blocked on 06.4-06 — sweep commit #6)*

- [x] 06.4-07-PLAN.md — SPEC Req. 8 (dialyzer/credo prune): re-verify each of the 9 entries in `.dialyzer_ignore.exs`, rip stale entries, retain ones with `Why kept:` rationale; review and prune stale `# credo:disable-for-*` directives (commit: `chore(06.4): prune stale dialyzer ignores and credo disable directives`)

**Wave 8** *(blocked on 06.4-07 — sweep commit #7; MUST land last among code commits because the gate fails if any residual remains)*

- [x] 06.4-08-PLAN.md — SPEC Req. 6: extend `test/eclipse/teardown_grep_test.exs` with `@req3_pattern` (POSIX-ERE-safe terminator class `($|[^_a-zA-Z0-9])` per BLOCKER-1 — correctly excludes `@trigger_tables` identifier) + `Req. 3 — no residual back-compat surface in lib/ and test/` test; mutation-test proof captured via `# Phase 9.9 — mutation` injection into `lib/eclipse/application.ex` + revert; `@trigger_tables` intact (10 hits); 3 teardown tests pass; full suite 604 → 605 (commit `40cee03`: `test(06.4): extend teardown_grep_test with Req. 3 residual-pattern gate`)

**Wave 9** *(blocked on 06.4-08 — sweep commit #8; final SHA backfill + 15-gate verification)*

- [x] 06.4-09-PLAN.md — Pass-2 final SUMMARY.md: backfill commit SHAs into every `rip`/`reframe` row, append `## Post-sweep baselines` table round-tripping Plan 01's pre-sweep tool counts, capture verbatim mutation-test failure output (SPEC §AC #10), enumerate the 3 removed tests, run all 15 SPEC §Acceptance Criteria gates (commit: `docs(06.4): SUMMARY.md — audit findings and dispositions`)

Cross-cutting constraints:

- **Audit-first two-pass execution (D-01):** Wave 1 captures every finding in SUMMARY.md BEFORE any source edits. Waves 2-8 execute the 7 SPEC §Constraints sweep commits in locked order. Wave 9 backfills SHAs.
- **Atomic-revertable commits (SPEC §Constraints):** Each plan = one commit; commit message prefix is enforced as an acceptance criterion. Sweep order matters: the Req. 6 grep-gate extension (Wave 8) lands LAST among code commits so it doesn't fail intermediate sweeps; the final SUMMARY.md commit (Wave 9) lands last and backfills SHAs.
- **Decision-ID preservation (SPEC §Constraints):** `git grep -cE 'D-[0-9]+|T-[0-9]+-[0-9]+' lib/` MUST equal the pre-sweep baseline of 299 post-phase. The Phase-tag scrub (Wave 4) explicitly preserves `D-NN` / `T-NN-NN-NN` / `HI-NN` / `WR-NN` / `M-NN` / `IN-NN` / `BL-NN` / `CR-NN` cross-refs verbatim.
- **Test count delta ≥ −2 (SPEC §Constraints):** 2 regression tests removed in Plan 02, 1 obsolete CompileError-assertion test removed in Plan 05, 1 new Req. 3 test added in Plan 08 → net −2. All removed tests enumerated in Wave 9 SUMMARY.md with rationale.
- **Tool baselines monotonically non-increasing (SPEC §Constraints):** `mix xref unreachable`, `mix dialyzer` (+ `ignore_warnings.exs` entries), `mix credo --strict`, `mix compile --warnings-as-errors --force` all round-trip equal-or-better in Wave 9 post-sweep baselines vs Wave 1 pre-sweep baselines.

### Phase 6.1: Long-running chain controls (INSERTED, REPLAN)

**Goal**: Two new chain primitives that make `reset_on_prompt: false` chains safe to use in production: a `cancel_on` decorator that aborts the chain on an explicit cancellation line (no handler fire, cursor cleared), and a `timeout:` chain-root option that passively expires a cursor after N ms of no advance. Together they bound the lifetime of long-running chains (channeled actions, cross-prompt state machines) so a missed terminator can't leak cursors forever.
**Depends on**: Phase 6 (chain DSL substrate, cursor advance machinery) + the PR 18 amendment (quick task `260505-itv-phase-6-1-dsl-amendment`) which delivers the new positional-flag DSL surface and step-keyed `MatchContext` shape that 6.1's plans will build on.
**Inserted**: 2026-05-04, post-Phase-6 completion. **Replanned 2026-05-05** — original match_n scope obsoleted by the PR 18 prompt-as-flush change; new scope addresses the *opposite* problem (chains that explicitly opt out of prompt-flush). **Re-narrowed 2026-05-05 (later that day)** — DSL surface refinement and MatchContext step-keyed restructure were briefly folded into 6.1 then pulled forward as a PR 18 amendment so the in-flight 6.0 review surface stays stable through merge. 6.1 returns to its single-scope shape.

**Decisions**:

- `cancel_on {source, pattern}` — bare-macro decorator stacked above the chain's `def`, mirrors the shape of `match`/`then`/`then_maybe`. While the cursor is alive (any step ≥ 1), if a segment matches any `cancel_on` pattern, clear the cursor and drop the segment from the bucket walk. No handler call. Multiple `cancel_on` per chain compose as OR. If you also want side-effects on cancel, declare a separate length-1 chain for that line — keeps the success path single-purpose.
- `timeout: <ms>` — chain-root option on `match`. Stored on the `%Eclipse.Chain{}` skeleton; the dispatcher arms `Process.send_after(self(), {:cursor_timeout, key}, ms)` on cursor entry and re-arms on each advance. On firing, clear the cursor (same path as `cancel_on` — no handler call). Default `nil` (no timeout). Recommended for `reset_on_prompt: false` chains and GMCP-rooted chains where prompt-flush isn't available.
- Cursor ETS row reshape: `{key, step_index, ctx}` → `{key, step_index, ctx, timer_ref}`. The reshape is the largest single change; it touches every cursor read/write site in `Eclipse.Middleware.TriggerDispatcher`. cancel_on rides on the same reshape (uses the timer_ref slot only when timeout is set) so both features land in one cursor migration.
- Conditional chains: `cancel_on` and `timeout:` clear the cursor without invoking the synchronous resolver path (same rule as prompt-flush — `:conditional` chains never fire from non-terminator events).

**Plans**: 5 plans in 4 waves

Plans:

**Wave 1**

- [x] 06.1-01-PLAN.md — D-02 `__before_compile__` migration: move `handle_info` / `handle_call` defaults from `__using__/1` to module-end injection; add default no-op `handle_info({:chain_cancelled, _, _}, state)` per SPEC Req. 10; `require Logger` unconditional at top of injected quote (REVIEWS amendment); new `ChainCancelObserver` fixture + 2 tests

**Wave 2** *(blocked on Plan 01 completion — both modify `plugin.ex` quote blocks)*

- [x] 06.1-02-PLAN.md — DSL surface (Reqs 1, 2, 6, 7 compile-time + D-01 + D-05): extend `%Eclipse.Chain{}` with `:cancel_on`, `:timeout`, `:idle_timeout` fields; add `cancel_on/1` bare-macro + `@eclipse_cancel_on` accumulator; spec-opt key whitelist (folded-in pre-existing-bug fix); `validate_chain!/2` extension for length-N rules + type validation + `:infinity` normalization + implicit-10s default + both-disabled CompileError; non-first-step `timeout:` ignored test (REVIEWS amendment); 13+ new compile-time tests

**Wave 3** *(blocked on Plan 02 — cursor migration depends on `chain.cancel_on` / `chain.timeout` / `chain.idle_timeout` skeleton fields)*

- [x] 06.1-03-PLAN.md — Cursor ETS row reshape (SPEC Req. 8 / D-03 / D-04): migrate `:ets.insert_new` to 5-tuple at `chain_runner.ex:89`; widen 3 `:ets.match_delete` sites + 4 test pattern-binds in lockstep; introduce unified `delete_cursor/2` helper returning `:deleted | :already_deleted` discriminator (REVIEWS amendment) and cancels both timer slots before `:ets.delete`; migrate `reset_cursors_on_prompt/5` from raw `:ets.delete/2` to unified helper (REVIEWS amendment); `match_delete_with_timer_cancel/2` helper with literal-`:_`-atom `inject_ref_vars/1` guard (REVIEWS amendment); expand `update_cursor`/`advance_cursor` signatures for Plan 05's idle re-arm threading (args accepted but unused in Plan 03); zero behavior change visible to plugins

**Wave 4** *(blocked on Plan 03; Plans 04 and 05 run in parallel — modify different functions in chain_runner.ex / trigger_dispatcher.ex and add different tests; no file overlap beyond shared helper presence)*

- [x] 06.1-04-PLAN.md — `cancel_on` runtime (SPEC Reqs 1, 3, 4, 5; D-05; Req. 9 `:cancel_on` reason): cursor-walk precedence pass at `trigger_dispatcher.ex:190-220` evaluates cancel patterns BEFORE step advance; `is_nil(chain)` cond arm calls `delete_cursor/2` (REVIEWS amendment); `notify_chain_cancelled/2` + `cancel_match?/3` helpers in ChainRunner; `ChainCancelOn` fixture; 7+ integration tests for OR composition / pass-through / no-cursor no-op / cancel-wins / Req. 9 `:cancel_on` reason / nil-skeleton cleanup
- [x] 06.1-05-PLAN.md — Timer runtime (SPEC Reqs 6, 7, 9 (`:absolute_timeout` / `:idle_timeout`), 11; D-01 / D-04): `arm_deadline_if_set/2` + `arm_idle_if_set/2` helpers; `maybe_start_chain` initial-arm; `update_cursor` idle re-arm on real advance only (`new_step_index > old_step_index` guard); new `handle_info({:cursor_timeout, key, timer_ref, reason}, state)` clause in dispatcher GS implementing Req. 11 race contract via slot-correlation_ref-vs-message-ref comparison; `notify_chain_cancelled` gated on `:deleted` discriminator from `delete_cursor/2` (REVIEWS amendment, prevents duplicate `:chain_cancelled` race); `corr_ref` / `sa_ref` naming + atomicity comment on multi-element `:ets.update_element` (REVIEWS cosmetic); `ChainTimeout` + `ChainIdleTimeout` fixtures; 11+ integration tests including the synthetic-injection deterministic Req. 11 race test AND the synthetic-interleaving duplicate-notification race test

**Wave 5** *(gap closure; blocked on Plan 05 — both modify the `:cursor_timeout` handler and cursor row shape)*

- [x] 06.1-06-PLAN.md — Gap closure: cursor row 5-tuple → 6-tuple migration (Decision G-01). Slot 6 = `notify_pid` captured from `chain.notify` at `maybe_start_chain` insert time. `:cursor_timeout` handler emits `{:chain_cancelled, chain_id, reason}` from cached slot 6 without `lookup_skeleton/2`, closing the BL-02 race window where a concurrent owner-:DOWN sweep dropped the skeleton between timer fire and notification. Lockstep widens 3 match-spec sites (unregister L587, cleanup_owner_down L835, cleanup_conn_down L875), 1 insert site, 4 pattern-bind sites, `inject_ref_vars/1`, and 3 test cursor-tuple literals. SPEC.md / CONTEXT.md amended with end-of-file Gap Closure Amendment blocks (additive — original Req. 8 / Req. 9 / D-03 text untouched). +1 BL-02 race regression test via synthetic injection.

**Wave 6** *(gap closure; blocked on Plan 06 — `inject_ref_vars/1` ArgumentError + handler doc-comments assume 6-tuple shape)*

- [x] 06.1-07-PLAN.md — Gap closure: BL-01 silent-drop documentation (Decision G-02 — no new reason atoms), BL-03 defensive catch-all on `apply_chain_effect_with_notify_flag/3` (Decision G-03), and Decision G-04 warning bundle: WR-04 (`inject_ref_vars/1` → `ArgumentError` with fix-hint), WR-05 (`delete_cursor/2` malformed-key returns `:already_deleted`), WR-02 (notify-before-cancel ordering doc), WR-03 (cursor-resurrection mitigation doc), IN-04 (ghost-timer-on-restart doc). +1 BL-03 test via `ExUnit.CaptureLog`.

**Wave 7** *(gap closure; blocked on Plan 07 — closes the four post-gap-closure REVIEW.md findings that the Plan 06 lockstep 5→6-tuple migration missed; test-side coverage gap that Plan 07's production-side fixes uncovered)*

- [x] 06.1-08-PLAN.md — Gap closure (Decision G-05): BL-01 (NEW from REVIEW.md) — widen HI-04 unregister-sweep test match-specs at `chain_dispatcher_test.exs:1015,1024` from 5-tuple to 6-tuple shape (the sibling HI-04 :DOWN test was widened by Plan 06; this one was missed); WR-01 — reconcile contradictory `@doc` paragraphs on `match_delete_with_timer_cancel/2` (paragraph 1 still claims 5-tuple + `FunctionClauseError`); WR-02 — update stale "5-tuple cursor row" companion comment to mirror the sibling at L890-893; IN-01 — harden `wait_until/1` (Decision G-05 — Minimal fix: `:timeout` accumulator surfaces missed waits as MatchError instead of vacuous `:ok` pass; root cause of why BL-01 hid undetected). Mutation-test regression-detection proof captured in SUMMARY. Zero production-behavior change (only the WR-01 docstring rewrite touches `lib/` and that is text-only). +0 new tests.

Cross-cutting constraints:

- D-01 (timeouts ship with safety-net defaults) — Plan 02 (compile-time resolution + new CompileError class) and Plan 05 (runtime arming honors resolved values).
- D-02 (`__before_compile__` clause migration + new no-op for `:chain_cancelled`) — Plan 01 entirely; Plans 04/05 rely on the no-op clause to silently absorb `:chain_cancelled` in fixtures that don't override.
- D-03 (5-tuple cursor row, slots 2/3 preserved) — Plan 03 (shape migration) and Plan 05 (timer-ref slots written).
- D-04 (idle re-arm inside `update_cursor/N`, prior ref threaded down) — Plan 03 (signature expansion, inert) and Plan 05 (body activation).
- D-05 (cancel_on on `%Eclipse.Chain{}` skeleton + cursor-walk precedence) — Plan 02 (struct field + grouping) and Plan 04 (runtime evaluation).
- Req. 11 race contract — Plan 05 only (slot-ref vs message-ref comparison in the new `:cursor_timeout` handle_info clause).
- D-03 amended 2026-05-11 (Plan 06 Gap Closure) — cursor row widens from 5-tuple to 6-tuple; slot 6 = `notify_pid`. SPEC.md + CONTEXT.md carry end-of-file Gap Closure Amendment blocks; original locked text preserved.
- Req. 9 boundary tightened 2026-05-11 (Plan 06 Gap Closure) — five silent paths enumerated explicitly: natural completion, conn-:DOWN, owner-:DOWN, unregister, prompt-flush. No new reason atoms (Decision G-02). Plan 07 documents the intentional silent-drop at the source sites.

**UAT regression targets**:

1. Channeled-action chain with `reset_on_prompt: false` + `cancel_on` for the interrupt line: confirm cursor clears + no handler fire when the cancel line arrives.
2. Same chain with a 30s `timeout:`: confirm cursor clears + no handler fire after the deadline elapses with no advance.

### Phase 6.2: Trigger enable/disable + one-shot effects (INSERTED)

**Goal**: Plugins can (a) flip individual triggers and chains on/off at runtime without unregistering or reconstructing structs, (b) declare triggers as disabled-by-default at the decorator level, and (c) request one-shot `:gag_once` / `:replace_once` effects that auto-revert after a single match. Together these close the gap that today forces plugin authors into hand-built imperative `register/1` calls for any "combat-only" or "background-query suppression" pattern.
**Depends on**: Phase 6 (Trigger/Chain structs, six direction-tagged buckets, chain-marker rows, `apply_trigger/4` hot path, `update/2` field-whitelist plumbing). Should not conflict with Phase 6.1 if 6.1 lands first — 6.1 reshapes the cursor ETS row to add `timer_ref`; 6.2's hot-path read is on the bucket-walk row (`%Eclipse.Trigger{}` / chain-marker map), not the cursor row, so the two reshapes are orthogonal.
**Inserted**: 2026-05-06. Surfaced during a design discussion on whether `oc_then_maybe` should accept `:conditional` (it shouldn't — see PR 18 notes); the broader question "how would a plugin pause a trigger temporarily, or gag the response to a background query?" had no clean answer today beyond hand-built imperative `register/1` (which loses every ergonomic feature of the `oc_match` decorator pipeline) or `unregister`+`register` round-trips. The two halves of the surface — lifecycle on/off and one-shot effects — share enough plumbing (`update/2` field-whitelist, the new `original_effect` field) that they fit cleanly in one phase.

**Decisions**:

*Lifecycle on/off:*

- `enabled: true` field added to `%Eclipse.Trigger{}` (`lib/eclipse/trigger.ex:62`) and `%Eclipse.Chain{}` (`lib/eclipse/chain.ex:84`) defstructs, default true. `@enforce_keys` not extended — fresh structs default to enabled.
- Chain-marker ETS rows (the `%{__chain__: true, ...}` maps written into direction-tagged buckets for length-N chains by `Eclipse.Triggers.register_chain/1`) carry the `enabled` bit too. The bit is sourced from the chain skeleton at registration time and copied onto the marker so the bucket-walk branch can short-circuit without a skeleton lookup.
- Public API: `Eclipse.Triggers.enable/1,2`, `disable/1,2`, `enable_all/0,1`, `disable_all/0,1` — thin wrappers over the existing `update/2` GenServer call path. Owner inferred from `self()` for the 1-arity forms; 2-arity accepts an explicit owner pid (mirrors `unregister/1,2`). `_all` variants iterate the six direction-tagged buckets and flip every row owned by `self()` (or the supplied pid) in a single GenServer call.
- Hot-path branch in `Eclipse.Middleware.TriggerDispatcher.apply_trigger/4` (`lib/eclipse/middleware/trigger_dispatcher.ex:242`) — `if t.enabled, do: …, else: acc` for the `%Eclipse.Trigger{}` clause, same on the `%{__chain__: true} = marker` clause. Cost is one struct/map field test per row per segment — noise compared to regex matching.
- Storage model rejected: a separate `:disabled` ETS table per direction-bucket (12 tables instead of 6) — would zero the hot-path branch but doubles registration paths and complicates `update/2`'s direction/source migration. Not worth it for noise-level savings.
- In-flight chain cursor semantics: **active cursors run to completion**. `enabled` is only checked on the bucket-walk start path (`ChainRunner.maybe_start_chain`); the cursor-advance path does not re-check. Disabling a chain stops NEW cursors from being written; existing cursors finish per their normal advance/complete/prompt-flush rules. A `drop_in_flight: true` opt on `disable/2` is documented as a future additive extension; out of scope for v1.
- Conditional triggers: disable is a pure dispatch-skip. No interaction with the synchronous `GenServer.call(plugin_pid, {:resolve_conditional, ...})` machinery.
- Persistence across dispatcher restart: NOT shipped. ETS tables are recreated fresh on dispatcher start; declarative chains re-register on plugin init via `__eclipse_register_chains__/0` (with `enabled` taken from the spec-opt — see below). Plugins that need persistent disable for runtime-toggled triggers must track the disabled set in their own state and re-call `disable/1` from `eclipse_init/1` — same volatility story as imperative `register/1` documented in `lib/eclipse/triggers.ex:47-61`. Document; don't engineer.

*Disabled-by-default decorator opt:*

- New spec-opt: `oc_match SPEC, ..., enabled: false` (also valid as `enabled: true` for symmetry / explicitness). Carried through the macro pipeline onto the registered `%Eclipse.Trigger{}` (length-1) or `%Eclipse.Chain{}` (length-N) struct. Default `true` when omitted (preserves Phase 6 semantics).
- Use case: combat plugins declare damage/affliction triggers in their natural `oc_match` location with `enabled: false`, then `Eclipse.Triggers.enable_all(self())` (or selective `enable/1` calls) on combat entry, `disable_all(self())` on combat exit. No imperative struct construction, no loss of `(?&pattern)` / do-block / arity-check ergonomics.
- Compile-time `oc_match SPEC, :enabled, false` flag form NOT supported — `enabled` is a spec-opt (lives in the keyword list inside the SPEC tuple), not a positional flag. Keeps the positional-flag surface (`:gag` / `:replace` / `:conditional` / `:server` / `:client`) reserved for effect+direction.

*One-shot effects:*

- New effect kinds: `:gag_once` and `:replace_once` (the latter takes a value or closure, same shape as `:replace`).
- New field on `%Eclipse.Trigger{}`: `original_effect: nil | effect()`. Stashes the prior effect when a one-shot is set; cleared on first match. `nil` when no one-shot is pending.
- Public API: `Eclipse.Triggers.gag_once/1,2`, `replace_once/2,3` — thin wrappers that read the current effect, call `update/2` with `effect: :gag_once` (or `:replace_once`) and `original_effect: <prior>`. 1-arity / 2-arity / 3-arity follow the same owner-inference convention as the rest of the API.
- Hot-path consumption in `apply_effect/3` (and the chain runner's terminator path): on match, build `new_seg` with the gag/replace applied, then atomically `:ets.update_element/3` to flip `effect` back to `original_effect` (or `:none` if `nil`) and clear `original_effect`. Single-segment-window — a second matching segment in the same dispatcher pass after the swap completes sees the reverted effect (correct).
- Compile-time guard: declarative `oc_match SPEC, :gag_once` / `:replace_once` (positional or in spec-opts) raises `CompileError` with a message pointing at `Eclipse.Triggers.gag_once/1,2` / `replace_once/2,3`. One-shot effects are runtime-only by definition; "fire once then revert" only has meaning relative to a runtime state change.
- Length-1 only for v1, mirroring the existing `:gag` / `:replace` length-1 constraint enforced by `validate_chain!/2`. Multi-step `:gag_once` / `:replace_once` is a follow-up if it earns its keep — gating it is one line in `validate_chain!/2`'s effect whitelist.
- Prompt-flush firings (`reset_cursors_on_prompt`) do NOT consume the one-shot token. The `:gag_once` / `:replace_once` slot is reserved for an actual terminator match; prompt-flush already suppresses effect application per the existing rules at `plugin.ex:171-173`.

**UAT regression targets**:

1. Length-1 trigger lifecycle: register with `enabled: false`, send matching segment, confirm NO notify; `enable(id)`, send matching segment, confirm notify; `disable(id)`, confirm NO notify resumes.
2. Length-N chain disabled BEFORE first match: send root-step segment, confirm no cursor written to `:eclipse_chain_cursors`.
3. Length-N chain disabled MID-CHAIN (cursor in flight): send subsequent step segments, confirm cursor advances and chain completes normally — disable does not interrupt in-flight work.
4. `enable_all` / `disable_all` from a plugin's own context — confirm flips ALL of the plugin's rows across all six buckets in one call; other plugins' rows untouched.
5. Cross-plugin: `disable(id, other_owner_pid)` — confirm only the targeted owner's row flips; same id under a different owner unaffected (per D-23 `{owner_pid, id}` keying).
6. `gag_once`: register a length-1 `:none`-effect trigger; `gag_once(id)`; send matching segment, confirm `seg.gagged?: true` AND handler fires AND ETS row's effect is back to `:none` and `original_effect` is `nil`. Send another matching segment, confirm passes through normally.
7. `replace_once`: same shape with a literal value and with a `(captures, seg) -> binary` closure; confirm replacement applied once then reverted.
8. `gag_once` over a `:replace`-declared trigger: confirm `original_effect` correctly stashes `{:replace, fn}` and restores it (not `:none`).
9. Compile-time rejection: a test plugin with `oc_match SPEC, :gag_once` and one with `oc_match SPEC, ..., gag_once: true` both raise `CompileError` pointing at the runtime API.

**Plans:** 6/6 plans complete

Plans:

- [x] 06.2-01-PLAN.md — Wave 0 RED test scaffolds (chain_struct + triggers + trigger_dispatcher + chain_dispatcher + plugin + pattern_macro test files)
- [x] 06.2-02-PLAN.md — Wave 1 substrate (Trigger + Chain defstruct extensions; chain-marker map enabled + original_effect keys)
- [x] 06.2-03-PLAN.md — Wave 2 hot-path enabled gate + apply_effect :gag_once / {:replace_once, _} clauses + revert_one_shot helper + chain_runner parallel revert per D-15
- [x] 06.2-04-PLAN.md — Wave 3 dispatcher GenServer messages + Eclipse.Triggers public API (8 new functions) + validate_chain_effect length-1 extension
- [x] 06.2-05-PLAN.md — Wave 4 macro pipeline (:enabled spec-opt + :gag_once/:replace_once two-surface CompileError + validate_chain! length-1 cond extension)
- [x] 06.2-06-PLAN.md — Wave 5 UAT regression coverage (9 ROADMAP targets) + VALIDATION.md mapping + blocking-human-verify phase gate

### Phase 6.3: Chain cancellation handler decorator (INSERTED, PROPOSED)

**Goal**: Co-locate chain cancellation handlers with the chain declaration via a new bare-macro `on_chain_cancelled do ... end` decorator. Authors write reason-specific handlers (`:cancel_on` / `:absolute_timeout` / `:idle_timeout`) adjacent to the chain `def`, compiling to the same `handle_info({:chain_cancelled, id, reason}, state)` clauses the macro pipeline already emits via Phase 6.1's `__before_compile__/1` injection. SPEC Req. 10 default no-op stays intact — plugins without an `on_chain_cancelled` block silently absorb the message exactly as today.
**Depends on**: Phase 6.1 (`{:chain_cancelled, id, reason}` message contract, default `handle_info` no-op, `__before_compile__/1` clause-injection boundary, sentinel-attribute discriminator pattern from Plan 01). Phase 6.1 must be merged before 6.3 plans. Should not conflict with Phase 6.2 — 6.2 changes the `%Eclipse.Trigger{}` lifecycle surface and the `apply_trigger/4` hot path; 6.3 only adds clauses inside `__before_compile__/1`'s `handle_info` injection pipeline.
**Inserted**: 2026-05-14. Surfaced post-6.1 ship while reviewing the example DSL in PR #21's body — the three-line `handle_info({:chain_cancelled, :on_channel, :cancel_on | :absolute_timeout | :idle_timeout}, _)` pattern repeats per cancellation-aware chain and lives spatially apart from the chain's `oc_match` / `oc_then` / `cancel_on` decorators. The repetition is cheap; the apartness hurts readability for plugins with many cancellation-aware chains.

**Decisions** *(open — to be locked via `/gsd-spec-phase 6.3` → `/gsd-discuss-phase 6.3`)*:

*DSL surface:*

- `on_chain_cancelled do ... end` bare-macro decorator immediately above a chain `def`. Same line-claim-cursor approach as `cancel_on` / `oc_match` (via `__on_definition__/6` line metadata). Pairs with the chain by def position, not by explicit `id:`.
- Inside the `do` block: case-style clauses keyed on `reason` atom. The three SPEC-locked reasons (`:cancel_on` / `:absolute_timeout` / `:idle_timeout`) are accepted; any other atom raises `CompileError` (mirrors `notify_chain_cancelled/2`'s runtime guard's fail-fast invariant).
- `state` is implicitly bound in each clause. Last expression is the new state. Compiles to `def handle_info({:chain_cancelled, <chain_id>, :cancel_on}, state), do: {:noreply, <expr>}`.
- `on_chain_cancelled` on a length-1 chain raises `CompileError` (no cursor → no cancellation). Mirrors the `cancel_on` / `timeout:` / `idle_timeout:` length-N rules from 6.1.

*Module-level fallback (open question for discuss-phase):*

- Second decorator, `on_chain_cancelled_default do ... end`, declared once per module. Fires for any chain that doesn't have its own per-def block. Covers cross-cutting cancellation policy (always-log, always-emit-telemetry) without N near-duplicate per-def blocks.
- Precedence: per-def block wins; module default fills the gap; SPEC Req. 10 default no-op absorbs when neither is declared.
- Ship together with 6.3 (avoids follow-up amendment) vs. defer (keeps 6.3 surface minimal). Lock at discuss-phase.

*Compile target:*

- Per-def block compiles to N `def handle_info({:chain_cancelled, <id>, <reason>}, state), do: ...` clauses appended in `__before_compile__/1` AFTER any author `handle_info` clauses but BEFORE the macro's existing `:chain_cancelled` no-op default (which remains the catch-all for reasons NOT named by the block).
- Sentinel-attribute discriminator pattern (from 6.1 Plan 01) extends to flag per-chain-id which reasons have author-supplied clauses, so the `__before_compile__/1` pipeline emits correct precedence ordering.
- Zero runtime change. No new fields on `%Eclipse.Chain{}`. No `:eclipse_chain_cursors` row reshape. No new ETS tables.

**UAT regression targets**:

1. Per-def block with all three reasons: register a chain with `cancel_on` + `timeout:` + `idle_timeout:`; trigger each cancellation path; confirm the matching reason-clause runs and `state` mutations are observable from a subsequent call.
2. Per-def block with partial reason coverage (e.g., only `:cancel_on` declared): unhandled reasons (`:absolute_timeout` / `:idle_timeout`) fall through to module default OR Req. 10 no-op; confirm no logger warning, no crash.
3. Module-level `on_chain_cancelled_default` fallback: chain without its own block fires the module default for all three reasons.
4. Precedence: chain with BOTH per-def block AND module default — per-def wins for declared reasons; module default fills undeclared reasons; both observed in a single chain via the three cancellation paths.
5. Compile-time rejection: `on_chain_cancelled` on a length-1 chain raises `CompileError`; `on_chain_cancelled` with an unknown reason atom raises `CompileError` citing the three SPEC-locked reasons.
6. Backward compatibility: existing 6.1-style plugins (with hand-written `handle_info({:chain_cancelled, ...})` clauses) continue to work unchanged — D-02 author-clause-first matching from 6.1 Plan 01 is preserved.

**Plans**: 5 plans (3 shipped + 2 gap closure)

- [x] 06.3-01-PLAN.md — Wave 1: oc_on_cancelled + oc_on_cancelled_default macros, accumulators, claim-counter, attach helpers, length-1 validator (per-def decorator surface)
- [x] 06.3-02-PLAN.md — Wave 2: __before_compile__/1 clause emission with D-04 precedence + D-07 ordering, handle_info splice between :trigger_match and SPEC Req. 10 no-op
- [x] 06.3-03-PLAN.md — Wave 3: test suite (compile-time CompileError tests, runtime dispatch tests, 3 new fixtures in test_plugins.ex, full UAT-1..UAT-6 coverage)
- [x] 06.3-04-PLAN.md — Wave 4 gap closure: CR-01 orphan-detection pass for oc_on_cancelled (parity with cancel_on orphan check at lines 1407-1434) + CR-02 dedicated arm in validate_on_cancelled_head!/2 for bare-identifier matching SPEC-locked atom with 'did you mean :<atom>?' hint
- [x] 06.3-05-PLAN.md — Wave 5 gap closure: WR-02 unused-variable warning fix — new wrap_unused_reason_ast/2 helper wired into build_per_def_on_cancelled_clauses/2 + build_module_default_on_cancelled_clauses/3 so bound-variable wildcards like `reason -> body` (body not referencing `reason`) compile cleanly under --warnings-as-errors; D-08 var-name preservation intact

### Phase 7: Events, Timers & Hot Reload

**Goal**: PubSub event system, timer-based scheduling, prompt evaluation loop, and live code reloading without dropping the telnet connection
**Depends on**: Phase 3
**Requirements**: TMR-01, TMR-02, TMR-03, EVT-01, EVT-02, HOT-01, HOT-02
**Plans:** 5/6 plans executed

Plans:

**Wave 0** *(test scaffolds — must land first)*

- [x] 07-01-PLAN.md — Wave 0 RED test scaffolds: events_test, timers_test, reload_test, plugin/oc_subscribe_test, file_watcher_test, lifecycle_events_test (skipped describes per VALIDATION.md row); extend test_plugins.ex with Subscriber/TimerUser/Reloadable fixtures and connection_handler_test.exs with prompt/connection-lifecycle describes

**Wave 1** *(blocked on Wave 0 — Eclipse.Events foundation, 4 of 7 D-08 topics)*

- [x] 07-02-PLAN.md — Eclipse.Events pure module (publish/2, subscribe/1, unsubscribe/1) over PluginRegistry (D-01, D-07, D-10); :eclipse_plugin_loaded/_started/_stopped/_crashed emissions in PluginManager (D-08); plugin_registry.ex moduledoc enrichment; un-skip EVT-01 + 4 lifecycle describes

**Wave 2** *(blocked on Wave 1 — three plans parallel; no file overlap)*

- [x] 07-03-PLAN.md — ConnectionHandler emissions (closes 3 of 7 D-08 topics + TMR-02): :eclipse_connection_up/_down/_prompt; publish-after-dispatch ordering per D-18; client-direction prompts NOT published (server-only by construction)
- [x] 07-04-PLAN.md — Eclipse.Timers GenServer (TMR-01, TMR-03): after/2 + every/2 + cancel/1; caller-monitor sweep on :DOWN (D-15); pid-destination per D-16 (contrast with chain_runner registered-name timers); supervision-tree entry between TriggerDispatcher and Listener
- [x] 07-05-PLAN.md — oc_subscribe macro (EVT-02): bare-macro decorator + :eclipse_subscriptions accumulator; __before_compile__/1 emits __eclipse_register_subscriptions__/0 def + per-topic handle_info clauses; compile-time :eclipse_* reserved-prefix rejection for non-Eclipse modules (R4 mitigation); framework init/1 calls register_subscriptions

**Wave 3** *(blocked on Waves 1 + 2 — final wave; carries the file_system dep)*

- [x] 07-06-PLAN.md — Eclipse.Reload + Eclipse.FileWatcher + mix.exs file_system dep (HOT-01, HOT-02): reload/1 compile-first orchestration (Pattern 4) with five failure modes; :eclipse_plugin_reloaded fires on success only (D-26 — 7th of 7 topics); FileWatcher debounced 200ms (D-23) with .ex filter + lib/eclipse/plugins/ allowlist + in_flight guard (R3); conditionally supervised only when Mix.env() == :dev; blocking-human-verify checkpoint for file_system package legitimacy (slopcheck substitute)

Cross-cutting constraints:

- D-01 (PluginRegistry substrate) — Plan 02 (publish/subscribe wrap), all subsequent plans (consumers).
- D-08 reserved topics — Plan 02 emits 4 (plugin lifecycle), Plan 03 emits 2 (connection lifecycle) + 1 (prompt), Plan 06 emits 1 (reloaded) — TOTAL 7/7.
- D-09 :middleware_chain_changed NOT migrated — verified by Plan 02's broadcast_chain_changed preservation (no edit to that function).
- D-22 restart-drops-state — Plan 06 verifies via reregister_chains + reregister_subscriptions tests against Plan 05's macro pipeline.
- CLAUDE.md PluginManager-ETS-heir invariant — Plan 04 preserves supervision order; Plan 06 conditionally appends without disturbing it.
- CLAUDE.md macro invariant (require Logger position) — Plan 05 inserts AFTER require Logger; verified at __before_compile__/1 splice point.
- Phase 6.1 D-02 author-clauses-first ordering — Plan 05's per-topic handle_info clauses join the existing handle_info_overridable_ast machinery (DO NOT duplicate it).
- D-16 timer-destination inversion — Plan 04 uses pid destinations; documented in Eclipse.Timers.@moduledoc; chain_runner.ex unchanged.
- file_system dep is only: [:dev] — Plan 06 ships it; Plans 01-05 add zero packages; checkpoint:human-verify gates the install.

### Phase 8: Client Transport & Command Queuing

**Goal**: Pluggable client transport protocols and game command queue management — an `Eclipse.CommandQueue` plugin GenServer above `inject/2` managing all 14 Aetolia queue types with echo-sentinel FSM tracking and PubSub completion events
**Depends on**: Phase 5
**Requirements**: CMB-01, CMB-02
**Plans**: 3 plans in 3 waves

Plans:

**Wave 1** *(substrate — Wave 0 scaffold + module + public API)*

- [x] 08-01-PLAN.md — Wave 0 test scaffold + CommandQueue module: 14-type state map (D-11..D-13), append/budge/clear public API, sentinel-wrap formula (D-07), :eclipse_prompt/:eclipse_connection_up subscribe, fire-to-server via inject/2 (D-02/D-06) — CMB-01

**Wave 2** *(blocked on 08-01 — same file; FSM + lifecycle on the substrate)*

- [x] 08-02-PLAN.md — Imperative sentinel triggers (single gag+notify trigger, confirmed), SENDING→WAITING→READY FSM (D-08), :aetolia_queue_complete PubSub (D-09), throttle reset (D-10), death clear (D-14), immediate no-prefix (D-12) + axes2 + free ETS resolution with eqbal fallback (D-15) — CMB-02

**Wave 3** *(blocked on 08-01 + 08-02 — Application registration + phase gate)*

- [x] 08-03-PLAN.md — Register Eclipse.Plugins.CommandQueue in both Application startup branches (mirrors Ping autoload) + full phase-gate validation (mix test / compile / dialyzer / credo) — CMB-01, CMB-02

Cross-cutting constraints:

- Single production file (`lib/eclipse/plugins/command_queue.ex`) — Plans 01 and 02 modify it in serial waves (file-overlap forces ordering).
- D-02/D-06 inject/2 is the ONLY raw write primitive — CommandQueue calls it, never opens raw :gen_tcp (CLAUDE.md invariant).
- Atom-table safety — queue-type atoms come only from the closed compile-time `@all_types` map; `String.to_existing_atom/1` for all derivations, never `String.to_atom/1`.
- D-15 free queue is Phase-9-dependent (reads Phase 9's balance ETS table); falls back to eqbal when the table is absent.

### Phase 9: Combat Intelligence

**Goal**: Probabilistic state tracking, behavior tree engine, Elixir DSL routes, and runtime overrides
**Depends on**: Phases 7, 8
**Requirements**: CMB-03 through CMB-08
**Plans**: 5 plans in 5 waves
Plans:
**Wave 1**

- [x] 09-01-PLAN.md — Wave 0 RED test scaffolds for the BT SDK (engine/node/controller/model/state_provider/route/loop)

**Wave 2** *(blocked on Wave 1 completion)*

- [x] 09-02-PLAN.md — Behaviours (Node, StateProvider) + Controller/Model structs + 10 node structs (pure data)

**Wave 3** *(blocked on Wave 2 completion)*

- [x] 09-03-PLAN.md — Eclipse.BT.Engine tick/3 + Eclipse.BT.Route oc_* DSL macros (TDD)

**Wave 4** *(blocked on Wave 3 completion)*

- [x] 09-04-PLAN.md — Eclipse.BT.Loop GenServer: segment/provider ETS registries, prompt-driven tick dispatch, runtime overrides + GMCP intercept

**Wave 5** *(blocked on Wave 4 completion)*

- [x] 09-05-PLAN.md — Application autoload (after CommandQueue) + full phase gate + manual GMCP/priority human-verify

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
