# Feature Research

**Domain:** Developer tooling for an Elixir/OTP MUD proxy — session recording/replay, telemetry, debug tap, control channel, plugin author DX
**Researched:** 2026-06-10
**Confidence:** HIGH

---

## Feature Area 1: Session Recording & Replay (CMB-09..11)

### Table Stakes (Users Expect These)

| Feature | Why Expected | Complexity | Notes |
|---------|--------------|------------|-------|
| Raw stream capture with timestamps | Any proxy/tool that can't record its own traffic is blind; this is the PCAP equivalent | LOW | Serialize `%Segment{}` structs + monotonic timestamp to a binary log file. Use `:erlang.term_to_binary/1` for the frame, not JSON — binary format is faster to write on the hot path and round-trips the struct exactly. One append-only file per session. |
| Replay that drives the trigger engine | Without this you have a log viewer, not a test harness. The whole point is running routes against recorded data. | MEDIUM | Feed recorded segments through `Eclipse.Middleware.Chain.run/2` in a separate process. The existing `Chain.run` is already a pure function — no socket wiring needed. |
| Prompt-boundary stepping | MUD behavior is prompt-delimited, not time-delimited. Prompts are the natural "frame" boundary. Wall-clock time replay is wrong for automation testing. | MEDIUM | Replay one prompt-cycle at a time: all segments up to and including the next `:prompt` segment. Controlled by the test harness, not a timer. This matches how the BT.Loop already works. |
| ExUnit fixture integration | The replay harness must work from `test/` without a live MUD connection | MEDIUM | Expose a `start_supervised` helper that injects a replay context into the process tree. Already validated by ExVCR/ReqCassette pattern in the Elixir ecosystem: record once, replay deterministically. |

### Differentiators (Competitive Advantage)

| Feature | Value Proposition | Complexity | Notes |
|---------|-------------------|------------|-------|
| Divergence detection (CMB-11) | "Does my changed route produce the same commands as before?" replaces manual testing. No other MUD proxy has this. | MEDIUM | Capture `CommandQueue.append/2` calls during replay. Compare against a golden snapshot stored alongside the recording. Output is a diff: `expected: ["writhe", "stand"], got: ["writhe"]`. Structural diff, not textual. |
| Selective replay scope | Play back only the segments a specific plugin cares about; skip unrelated GMCP noise | LOW | Filter by `segment.source` + `segment.type` + GMCP header prefix. Pure filtering on the already-structured `%Segment{}`. |
| Recording as ExUnit fixture generator | Record a session once; the file becomes a fixture for all future route tests automatically | LOW | Store recordings in `test/fixtures/sessions/`. The replay helper reads from there. Pattern copied directly from ExVCR cassette storage. |

### Anti-Features

| Anti-Feature | Why Requested | Why Problematic | Alternative |
|--------------|---------------|-----------------|-------------|
| Wall-clock timing replay | "Feels more realistic" | Time-dependent triggers and timers fire at different clock offsets each replay run — non-deterministic results. The BT tick loop and chain timers use monotonic time and prompt boundaries, not wall clock. | Prompt-boundary stepping. Inject `:eclipse_prompt` events at the right segment positions. Timers need to be frozen or fast-forwarded explicitly via a test-mode hook. |
| Full telnet wire replay (raw bytes) | "Capture everything, replay everything" | Adds MCCP2 decompression + telnet parser to the replay path — enormous complexity for no benefit. The segments are already parsed. | Capture at the `%Segment{}` layer, above the parser. The wire bytes have already served their purpose. |
| Capturing from a third process / tap thread | "Non-invasive" | Adds synchronization between the capture process and the connection handler's hot path. Race conditions on segment ordering. | Inline capture: a dedicated `Eclipse.Middleware` stage (just before forward) appends the segment to an ETS-backed ring buffer. Zero GenServer hops on the hot path. |

**Dependencies on existing capabilities:**
- Requires `%Segment{}` (done), `Eclipse.Middleware.Chain.run/2` (done), `Eclipse.Plugins.CommandQueue` (done), `:eclipse_prompt` PubSub event (done).
- No new infrastructure needed for record/replay; this is pure orchestration of existing pieces.

---

## Feature Area 2: Telemetry / Latency Stats

### Table Stakes

| Feature | Why Expected | Complexity | Notes |
|---------|--------------|------------|-------|
| `:telemetry` span events on hot-path stages | The BEAM ecosystem standard; any Elixir library that adds latency without emitting telemetry events is a black box. Phoenix, Ecto, and Oban all follow this pattern. | LOW | Emit `[:eclipse, :middleware, :start/stop]`, `[:eclipse, :parser, :start/stop]`, `[:eclipse, :bt, :tick, :start/stop]`. Use `telemetry:span/3` — it handles monotonic_time delta and the exception variant automatically. |
| CommandQueue depth counter | Depth > 0 is "proxy is behind"; the most actionable single metric | LOW | `telemetry:execute([:eclipse, :command_queue, :depth], %{value: n}, %{})` after each append. Already available as queue length in `CommandQueue` state. |
| BT tick duration | "Is my route taking too long per prompt?" directly answers performance questions | LOW | Wrap `BT.Engine.tick/3` call in `telemetry:span/3` inside `BT.Loop`. |

### Differentiators

| Feature | Value Proposition | Complexity | Notes |
|---------|-------------------|------------|-------|
| Middleware latency per stage | Identify which plugin stage is slow; not just "the chain is slow" | MEDIUM | The chain runner already iterates stages; wrap each `module.process/2` call in a span with metadata `%{stage: module}`. HIGH value for diagnosing a slow conditional resolver. |
| Stats surfaced to client via GMCP | No context-switching to an IEx console to see latency stats | LOW | A periodic GenServer (every 5 seconds) aggregates ETS-backed counters and pushes them as `Eclipse.Debug.Stats` GMCP to the connected client. Uses `ConnectionHandler.inject/2` — already exists. |
| Parser throughput counter | Segments/second through the telnet parser; detects unusually noisy MUD states | LOW | Increment ETS counter per segment type in `TelnetParser`. Expose via stats GMCP. |

### Anti-Features

| Anti-Feature | Why Requested | Why Problematic | Alternative |
|--------------|---------------|-----------------|-------------|
| OpenTelemetry / distributed tracing | "Industry standard" | Single-process local proxy; distributed trace context propagation adds zero value. The overhead of OTEL spans on the hot path is measurable. | `:telemetry` events only. Any consumer (including OTEL exporters) can attach to telemetry events later if needed. |
| Persisted time-series metrics (Prometheus, etc.) | "Historical view" | This is a personal MUD proxy, not a production service. Adding a scrape endpoint + persistent storage is massive scope for marginal personal use. | In-memory rolling window (ETS + circular buffer pattern). Expose via stats GMCP or IEx. |

**Dependencies:** Requires `:telemetry` hex package (not yet in mix.exs — new dependency), `ConnectionHandler.inject/2` (done), `BT.Loop` (done), `CommandQueue` (done).

---

## Feature Area 3: Session Inspector / Debug Tap

### Table Stakes

| Feature | Why Expected | Complexity | Notes |
|---------|--------------|------------|-------|
| "Why didn't my trigger fire?" answer | The #1 debugging question in every trigger/alias system. Mudlet, TinTin++, and MUSHclient all expose trigger match traces in their debug windows. | MEDIUM | When a trigger is registered in debug mode (or globally toggled), emit `{:trigger_decision, id, segment, result}` PubSub events. The inspector subscribes and formats them. |
| Live decoded segment stream | See every `%Segment{}` as it passes through, with type/source/content | MEDIUM | A lightweight subscriber GenServer taps `Eclipse.Events` + an additional `:eclipse_segment` topic emitted from `ConnectionHandler` when tap mode is active. Tap mode is off by default — toggled via control channel GMCP. |
| GMCP payload display | See the raw JSON body of every GMCP message | LOW | Already decoded into `segment.body` (a map). The tap just formats `%{header: h, body: b}` to the client. |

### Differentiators

| Feature | Value Proposition | Complexity | Notes |
|---------|-------------------|------------|-------|
| Chain stage trace (gag/replace/pass per stage) | Shows not just whether a trigger fired, but which stage in a chain produced an effect | HIGH | Requires threading a trace accumulator through `Chain.run/2`. Currently the chain runner returns only the final segment. This is the mitmproxy-style "request/response with modification history" concept — high value, non-trivial. |
| Tap filter by segment type / GMCP header | Reduce noise: "show me only Char.Vitals GMCP and prompt segments" | LOW | The tap GenServer applies a filter spec from the control channel before forwarding to the client. Filter spec is a simple map. |
| Structured output to Mudlet side as GMCP | Inspector data arrives as `Eclipse.Debug.Tap` GMCP packets rather than inserted text lines — Mudlet scripts can render a custom debug panel | MEDIUM | Requires Mudlet-side consumer script (not an Eclipse concern). Eclipse just shapes the GMCP payload well. |

### Anti-Features

| Anti-Feature | Why Requested | Why Problematic | Alternative |
|--------------|---------------|-----------------|-------------|
| Always-on segment tracing | "I want to log everything forever" | Doubles the work per segment when the tap is on. On a high-frequency Aetolia combat session (~5 segments/prompt × ~1 prompt/second) this is manageable, but the default should be off. | Default-off, toggle via control channel. Auto-disable after N minutes of tap idle (no subscriber reading). |
| IEx-style REPL in the tap output | "Interactive debugging" | Scope creep. Eclipse is not a development environment. | IEx attached to the running node (`iex --remsh`) is the right tool for interactive debugging. The tap is read-only observation. |

**Dependencies:** Requires `Eclipse.Events` PubSub (done), `Eclipse.Triggers` notification system (done — already emits `{:trigger_match, ...}` messages), `ConnectionHandler.inject/2` (done). The chain trace variant requires changes to `Chain.run/2`.

---

## Feature Area 4: GMCP Control Channel

### Table Stakes

| Feature | Why Expected | Complexity | Notes |
|---------|--------------|------------|-------|
| `Eclipse.Proxy.Status` — proxy health + version | A client script needs to know the proxy is alive and what version it is. This is the "ping" of the control channel. | LOW | Reply with `{version, uptime_ms, connected_at, plugin_list}`. Handled in a dedicated trigger registered on client-direction GMCP. |
| `Eclipse.Proxy.Reload` — reload a named plugin | The core hot-reload DX operation; should not require an IEx console | LOW | Trigger calls `Eclipse.Reload.reload_module/1`. Already exists. Just needs a GMCP surface. |
| `Eclipse.Proxy.Triggers` — list active triggers | "How do I know what's registered?" is the second most common debug question after "why didn't my trigger fire?" | LOW | `Eclipse.Triggers.all_for_source/2` already returns trigger lists. Format as a GMCP payload. |

### Differentiators

| Feature | Value Proposition | Complexity | Notes |
|---------|-------------------|------------|-------|
| `Eclipse.Debug.TapOn` / `Eclipse.Debug.TapOff` — toggle the debug tap | Ties control channel to inspector; one GMCP command activates live segment stream | LOW | Sets a flag in the tap GenServer (or starts/stops the tap subscriber). |
| `Eclipse.BT.Status` — BT loop state (paused, hints, current segment) | Debugging a route without IEx | LOW | `BT.Loop` already has `get_hints/0` and `paused?/0` as sync calls. GMCP surface is trivial. |
| `Eclipse.Proxy.Plugins` — enable/disable a plugin | Remote plugin management without IEx | LOW | Calls `Eclipse.PluginManager.stop/1` or `start/1`. Already exists. |

### Anti-Features

| Anti-Feature | Why Requested | Why Problematic | Alternative |
|--------------|---------------|-----------------|-------------|
| Text-prefix commands (`#eclipse status`) | "Simpler than GMCP" | Ambiguous with game input; v1.0 already removed this for good reason (see PROJECT.md Key Decisions). Reopening it breaks the clean client/proxy boundary. | GMCP-only, as decided in v1.0. The Mudlet side fires a GMCP send on a keybind. |
| WebSocket / HTTP API | "Browser-accessible dashboard" | This is a local single-user proxy. Adding a web server doubles the dependencies and the attack surface for no use-case benefit. | IEx console or GMCP. |
| Arbitrary Elixir eval via GMCP | "Remote IEx" | Arbitrary code execution channel with no auth on a local socket is a footgun. | IEx attached to the node is the right tool for one-off eval. The control channel exposes specific named operations only. |

**Dependencies:** All GMCP control commands are triggers registered on client-direction GMCP — uses `Eclipse.Triggers.register/1` (done). All operations they call already exist. This feature area is almost entirely wiring.

---

## Feature Area 5: Plugin Author DX

### Table Stakes

| Feature | Why Expected | Complexity | Notes |
|---------|--------------|------------|-------|
| Real README with getting-started example | A system without a README is effectively inaccessible to new contributors | LOW | Cover: what Eclipse is, how to run it, how to write a plugin in 20 lines, where to find more docs. |
| Plugin author guide | The `oc_match` DSL, `oc_subscribe`, GMCP trigger registration, ETS access, BT route authoring, CommandQueue usage — none of this is discoverable from the README alone | MEDIUM | Markdown doc covering each DSL macro with a worked example. Mirror how Phoenix's HexDocs guides work: conceptual intro + one complete example per feature. |
| `mix eclipse.gen.plugin` scaffold | Phoenix has `mix phx.gen.context`. A comparable generator for Eclipse plugins removes the blank-page problem. | LOW | Uses `Mix.Generator` (stdlib). Outputs a `lib/plugins/my_plugin.ex` with `use Eclipse.Plugin`, `@moduledoc`, `eclipse_config/0`, and one skeleton `oc_match`. Analogous to `mix phx.gen` pattern — very low complexity, high perceived DX value. |
| `@spec` coverage on public surface | Dialyzer and tooling rely on specs. Plugin authors will call these functions; missing specs means no autocomplete or type checking. | LOW-MEDIUM | Pass over `Eclipse.Plugin`, `Eclipse.Triggers`, `Eclipse.Events`, `Eclipse.Timers`, `Eclipse.BT.Route`, `Eclipse.BT.Controller`, `Eclipse.Plugins.CommandQueue` public functions. |

### Differentiators

| Feature | Value Proposition | Complexity | Notes |
|---------|-------------------|------------|-------|
| Compiled example plugin in `lib/plugins/examples/` | A working example is worth 10 pages of docs. A ping-pong plugin and a simple stat-tracking plugin demonstrate the full lifecycle. | LOW | These also serve as integration test subjects. |
| `mix eclipse.gen.route` scaffold for BT routes | BT.Route DSL is the most complex authoring surface; a scaffold is most valuable where complexity is highest | LOW | Outputs a `use Eclipse.BT.Route` module with one skeleton node implementation. |
| Documented GMCP event catalog | Aetolia-specific GMCP headers are not documented anywhere in the codebase; a reference list saves hours of packet sniffing for new plugin authors | MEDIUM | Derived from Aetolia wiki + session recording. Belongs in the plugin author guide appendix, not in compiled code. |

### Anti-Features

| Anti-Feature | Why Requested | Why Problematic | Alternative |
|--------------|---------------|-----------------|-------------|
| Hex.pm publication of Eclipse as a library | "Make it reusable" | Eclipse is an application, not a library. Its plugin behaviour is a boundary for authors working in this codebase, not a published API contract. Publishing early locks in API shapes before they're validated against real game logic (v3.0). | Keep as a private application. Plugin authors are contributors to this repo, not consumers of a published hex package. |
| LiveDocs / interactive HexDocs web UI | "Discoverable docs" | Requires Phoenix, which is explicitly out of scope (PROJECT.md). | Standard ExDoc output at `mix docs`. Accessible from the filesystem. |

**Dependencies:** `Mix.Generator` (stdlib — no new dependency). `@spec` pass on existing modules. Guide authoring is pure writing.

---

## Feature Dependencies

```
Session Recording
    └──requires──> %Segment{} struct (done)
    └──requires──> Eclipse.Middleware stage (existing pattern, new stage)
    └──enhances──> ExUnit fixture integration

Session Replay
    └──requires──> Session Recording (files to replay)
    └──requires──> Eclipse.Middleware.Chain.run/2 (done)
    └──requires──> Eclipse.BT.Loop (done — tick target)

Divergence Detection
    └──requires──> Session Replay (need a replay run to compare)
    └──requires──> Eclipse.Plugins.CommandQueue (done — capture output)

Debug Tap (basic segment stream)
    └──requires──> Eclipse.Events PubSub (done)
    └──requires──> ConnectionHandler.inject/2 (done)
    └──enhances──> GMCP Control Channel (TapOn/TapOff commands)

Debug Tap (chain stage trace)
    └──requires──> Eclipse.Middleware.Chain.run/2 modification
    └──conflicts──> Chain.run/2 pure-function contract (need to add trace accumulator)

Telemetry events
    └──requires──> :telemetry hex package (NEW dependency)
    └──enhances──> Debug Tap (stats can be surfaced via same channel)

GMCP Control Channel
    └──requires──> Eclipse.Triggers.register/1 for client-GMCP (done)
    └──enhances──> Debug Tap (TapOn/TapOff commands)
    └──enhances──> Session Recording (start/stop recording command)

Plugin Scaffold Generator
    └──requires──> Mix.Generator (stdlib)
    └──independent of all runtime features

Plugin Author Guide
    └──requires──> @spec pass (write specs before documenting them)
    └──should precede──> v3.0 Aetolia work (guide enables plugin authors for that milestone)
```

### Dependency Notes

- **Chain stage trace requires Chain.run/2 modification:** The runner currently returns only the final `%Segment{}`. To trace per-stage effects, it needs to return `{final_segment, trace_list}`. This is a breaking change to the `Chain.run/2` contract — connection handlers and tests call it directly. Phase ordering: do this as part of the inspector phase, with a test suite update.
- **Divergence detection requires a "golden" snapshot:** First time you replay, you capture the output as the golden. Second time, you compare. The harness needs a `--capture` flag and a `--compare` flag (or an ExUnit assert helper). Keep this simple: a list of commands in order, serialized to a `.golden` file next to the `.session` recording.
- **Stats GMCP and tap GMCP share the same inject path:** Both features use `ConnectionHandler.inject/2`. They can share a single "debug output GenServer" that the tap and stats both publish to. Avoids two separate processes both calling inject.

---

## MVP Definition for v2.0

### Build in v2.0

- [x] Session recording (raw `%Segment{}` + timestamp to binary log) — unblocks everything else
- [x] Prompt-boundary replay through `Chain.run/2` — core test harness value
- [x] Divergence detection (CommandQueue output diff vs golden) — the stated v2.0 goal
- [x] `:telemetry` span events on hot path (parser, chain, BT tick, CQ depth) — low effort, high permanent value
- [x] Debug tap: live segment stream via GMCP, default off, toggle via control channel
- [x] "Why didn't my trigger fire?": trigger decision notifications when tap is active
- [x] GMCP control channel: Status, Reload, Triggers, TapOn/TapOff
- [x] `@spec` pass on public surface
- [x] `mix eclipse.gen.plugin` scaffold
- [x] Plugin author guide (README + guide doc)

### Defer to v2.x or v3.0

- [ ] Chain stage trace (requires breaking `Chain.run/2` contract change — validate need first against real Aetolia route debugging)
- [ ] Stats GMCP push (nice-to-have; IEx + telemetry events cover v2.0 needs)
- [ ] `mix eclipse.gen.route` scaffold (low value until v3.0 Aetolia route authoring begins)
- [ ] GMCP event catalog for Aetolia (belongs in v3.0 when the state providers are being written)

---

## Feature Prioritization Matrix

| Feature | User Value | Implementation Cost | Priority |
|---------|------------|---------------------|----------|
| Session recording | HIGH | LOW | P1 |
| Prompt-boundary replay | HIGH | MEDIUM | P1 |
| Divergence detection | HIGH | MEDIUM | P1 |
| `:telemetry` instrumentation | MEDIUM | LOW | P1 |
| Debug tap (segment stream) | HIGH | MEDIUM | P1 |
| Trigger decision notifications | HIGH | LOW | P1 |
| GMCP control channel (Status/Reload/Triggers) | MEDIUM | LOW | P1 |
| GMCP control channel (TapOn/TapOff) | MEDIUM | LOW | P1 |
| `@spec` pass | MEDIUM | LOW-MEDIUM | P1 |
| `mix eclipse.gen.plugin` | MEDIUM | LOW | P1 |
| Plugin author guide | HIGH | MEDIUM | P1 |
| Chain stage trace | HIGH | HIGH | P2 |
| Stats GMCP push | LOW | MEDIUM | P2 |
| `mix eclipse.gen.route` | LOW | LOW | P3 |
| Aetolia GMCP event catalog | HIGH | MEDIUM | P3 (v3.0) |

---

## Prior Art Summary

| System | Recording | Replay | Debug Tap | Control Channel |
|--------|-----------|--------|-----------|-----------------|
| Mudlet | Text-only log; no struct capture | Log viewer only; no replay engine | GMCP debug window (on/off toggle); trigger debug | None (client only) |
| TinTin++ | `#log` captures raw text | None | `#debug` flag per trigger | None |
| MUSHclient | HTML/text logs | None | "Recent triggers" view | None |
| mitmproxy | Full flow capture with timing | Client-side + server-side replay; heuristic request matching | Web UI with per-flow request/response + modification history | Python addon API |
| tcpdump/Wireshark | PCAP with nanosecond timestamps | `tcpreplay` (separate tool, timing-exact) | Protocol dissector tree | None |
| BastProxy | Raw text log files | None documented | Event system tracing | CLI command system |
| Eclipse v2.0 (target) | `%Segment{}` + timestamp, binary format | Prompt-boundary stepping through existing Chain.run | Segment stream + trigger decisions via GMCP, default-off | GMCP packages only |

Eclipse's replay approach is superior to all MUD prior art because it operates on decoded segments rather than raw text, and it reuses the production chain runner — what you test is exactly what runs in production.

---

## Sources

- Mudlet wiki: GMCP debug, logging, supported protocols — [Manual:Supported Protocols](https://wiki.mudlet.org/w/Manual:Supported_Protocols)
- TinTin++ manual: log command — [Manual log](https://tintin.mudhalla.net/manual/log.php)
- mitmproxy: flow replay — [Replay Flows](https://docs.mitmproxy.org/stable/web-tutorials/web-05-replaying-flows/)
- mitmproxy architecture: [DeepWiki](https://deepwiki.com/mitmproxy/mitmproxy)
- BastProxy MUD proxy: [GitHub](https://github.com/endavis/bastproxy)
- `:telemetry` BEAM library: [hexdocs.pm/telemetry](https://hexdocs.pm/telemetry/telemetry.html)
- Telemetry conventions: [Keathley blog](https://keathley.io/blog/telemetry-conventions.html)
- ExVCR record/replay pattern: [ElixirCasts](https://elixircasts.io/writing-tests-with-exvcr)
- ReqCassette (modern async-safe VCR): [GitHub](https://github.com/lostbean/req_cassette)
- Mix.Generator stdlib: [hexdocs.pm/mix](https://hexdocs.pm/mix/Mix.Generator.html)
- Erlang recon/redbug tracing: [AppSignal blog](https://blog.appsignal.com/2023/01/10/debugging-and-tracing-in-erlang.html)
- Event sourcing / deterministic replay: [Martin Fowler](https://martinfowler.com/eaaDev/EventSourcing.html)

---
*Feature research for: Eclipse v2.0 Developer Tooling*
*Researched: 2026-06-10*
