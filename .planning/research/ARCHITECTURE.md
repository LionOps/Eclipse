# Architecture Research

**Domain:** Developer tooling for an Elixir/OTP MUD proxy
**Researched:** 2026-06-10
**Confidence:** HIGH (all from direct codebase reading)

---

## Existing Architecture — Confirmed by Codebase Reading

```
Ranch Listener
    │  (TCP accept)
    ▼
Eclipse.ConnectionHandler  [per-connection GenServer — THE hot path]
    │
    ├─ server_parser: %Eclipse.TelnetParser{}   ← zlib state lives HERE
    ├─ client_parser: %Eclipse.TelnetParser{}
    ├─ line_buffer: %Eclipse.LineBuffer{}
    ├─ client_line_buffer: %Eclipse.LineBuffer{source: :client}
    ├─ server_chain: [{module, ets_table_or_nil}]   ← cached in state
    └─ client_chain: [{module, ets_table_or_nil}]   ← cached in state

Hot path (runs IN ConnectionHandler process, no GenServer hop):
  TelnetParser.feed/2 → process_server_events/2 → [%Segment{}]
       → Chain.run(server_chain, seg)              ← try/rescue wrapped
             → TriggerDispatcher.process/2         ← reads ETS directly
       → Segment.gagged?/1 gate
       → encode_with_terminator/1 → transport.send/2

Supervision tree (one_for_one):
  Eclipse.PluginRegistry   (Registry, :unique)
  Eclipse.EventRegistry    (Registry, :duplicate — PubSub)
  Eclipse.PluginSupervisor (DynamicSupervisor — plugin GenServers)
  Eclipse.PluginManager    (GenServer — ETS heir, chain index)
  Eclipse.Middleware.TriggerDispatcher  (GenServer + pure process/2)
  Eclipse.Timers           (GenServer)
  Eclipse.BT.Loop          (GenServer — prompt-driven tick)
  Eclipse.Listener         (Ranch — TCP server)
  [dev only] Eclipse.FileWatcher

Plugin GenServers (under PluginSupervisor):
  Eclipse.Plugins.Ping
  Eclipse.Plugins.CommandQueue
  [user plugins]
```

**Critical invariant:** `Chain.run/2` executes in the `ConnectionHandler` process. No `GenServer.call` is permitted on the hot path. Adding one stalls every connection.

---

## New Feature Integration Analysis

### 1. Session Capture — Tap Point and Process Ownership

**Where to tap:** After `TelnetParser.feed/2`, before segment processing. This is the right level because:
- Raw bytes before `TelnetParser` are MCCP2-compressed for part of the session — you would capture a mix of compressed and plain bytes with no clean boundary.
- The compression state lives inside `%TelnetParser{}` (confirmed in `telnet_parser.ex` — `zlib` field in struct, activated mid-stream). There is no separate pre-compression tap point that is accessible without coupling to parser internals.
- After `TelnetParser.feed/2` you have decoded events: `{:text, binary}`, `{:command, ...}`, `{:subneg, @gmcp, payload}` — these are the right granularity for replay.

**Concrete tap:** A new optional field `capture_sink: pid() | nil` in `ConnectionHandler` state. After `TelnetParser.feed/2` succeeds, if `capture_sink` is set, `send(capture_sink, {:session_capture, direction, events})` where `events` is the raw event list from the parser. This is a non-blocking `send/2` — fire and forget, no GenServer hop, no effect on the hot path.

**Why not a Transport wrapper:** The `Eclipse.Transport` behaviour (`transport.ex`) wraps the Ranch client socket only. The server socket uses `:gen_tcp` directly (not the Transport behaviour). A Transport wrapper would only intercept client-direction bytes at the socket level, missing the server direction entirely. More importantly, it would capture pre-decompression bytes on the server side — the captured log would be unusable for replay without re-implementing decompression.

**Process that owns the log writer:** A new `Eclipse.SessionCapture` GenServer, supervised under `Eclipse.Supervisor` (added to `Application.build_children/2`). `ConnectionHandler` sends async messages; `SessionCapture` owns the file handle and does all disk IO. This decouples disk latency from the connection hot path entirely. The `SessionCapture` GenServer holds `conn_pid → file_handle` in its state, opens a new file on `{:session_capture_start, conn_pid}`, writes events on `{:session_capture, direction, events}`, and closes on `{:session_capture_stop, conn_pid}` (triggered by `:eclipse_connection_down`).

**Connection to the existing event system:** `ConnectionHandler` calls `Eclipse.SessionCapture.start_capture(conn_pid)` (a cast) from inside `init/1` after the connection is established, and the capture stops via subscription to `:eclipse_connection_down`.

### 2. Replay — Injection Mechanism and Timer Behavior

**Recommended approach: `Eclipse.Transport` fake implementation + test-only ConnectionHandler startup.**

A replay transport module (`Eclipse.ReplayTransport`) that implements `Eclipse.Transport` behaviour but reads from a recorded event log instead of a live socket. This is the right abstraction because `ConnectionHandler.init/1` receives `transport` as an argument from Ranch — swapping the transport is the only seam that does not require changes to `ConnectionHandler` logic.

For replay, a `Eclipse.ReplayDriver` process:
1. Opens the session capture log.
2. Starts a `ConnectionHandler` via `proc_lib` directly (not through Ranch) — the same `start_link/3` interface but with `Eclipse.ReplayTransport` and a mock server socket.
3. The `ReplayTransport` provides a fake `client_socket` that delivers recorded events when `setopts(socket, active: :once)` is called.
4. A mock server socket (a port or a `gen_tcp`-connected loopback) receives injected client commands.

**Timer/BT tick behavior under replay:** The BT loop ticks on `:eclipse_prompt` PubSub events. During replay, the `ConnectionHandler` will still publish `:eclipse_prompt` when a prompt segment appears in the replay stream — so the BT loop ticks at the same points as in the original session. This is correct for divergence testing because the tick timing is event-driven, not wall-clock-driven. No special treatment needed.

**ExUnit fixture shape:** `Eclipse.Replay.start_link(log_path)` returns `{:ok, replay_pid}`. The fixture subscribes to `:eclipse_connection_up` to learn `conn_pid`, then subscribes to `:eclipse_prompt` to collect output segments for assertion. Session replay as an ExUnit fixture does not require a running Ranch listener — `ReplayDriver` starts `ConnectionHandler` directly.

### 3. Divergence Detection — Comparison Layer

**What to compare:** Segment-level output (client-bound `%Segment{}` list after `Chain.run/2`, before encoding) is the right comparison surface, not raw bytes. Reasons:
- Byte comparison would fail for any GMCP timestamp field that changes per run.
- Trigger-fire comparison alone misses gag/replace effects.
- Decoded segment comparison catches meaningful behavioral divergence: did the same lines get gagged, replaced, or passed through?

**Mechanism:** A new `Eclipse.DivergenceDetector` middleware module (implements `Eclipse.Middleware`) at a very high priority (e.g. `priority: 999`) that runs at the end of both chains. In replay mode, for each segment it calls `Eclipse.Replay.record_segment(seg)` (async `send/2`). The replay driver compares the collected segments against the reference log after replay completes.

The middleware approach fits naturally: it runs in-process with no GenServer hop, and it can be loaded/unloaded dynamically via `PluginManager` — present during replay, absent during live play.

**Alternatively** (simpler): a PubSub-based tap. The `ConnectionHandler` publishes a `:eclipse_segment_processed` event after each segment exits the chain. The divergence detector subscribes to this topic. This avoids adding a middleware stage but sacrifices the ability to see gag/replace effects in-path (PubSub fires after the chain, so gagged segments would need an explicit flag).

**Recommendation:** Use the PubSub approach for simplicity. Publish `{:eclipse_segment_processed, %{conn_pid: pid, seg: seg}}` after `Chain.run/2` in `run_chain_and_emit/3`. The divergence detector subscribes and records. Gagged segments are included in the event (gag is a flag on the segment, not a filter before the publish).

### 4. `:telemetry` Integration — Hot-Path Safety

**Key constraint:** `:telemetry.execute/3` is a synchronous call that fans out to attached handlers. The BEAM documentation confirms handlers run in the caller's process. This means `:telemetry.execute/3` in `ConnectionHandler` runs in the connection process — it is synchronous but local (no GenServer hop), so it is safe as long as telemetry handlers are fast.

**Where to place calls:**

| Measurement | Where | Call |
|---|---|---|
| Parser throughput (bytes in, events out) | In `handle_info({:tcp, socket, data}, ...)` after `TelnetParser.feed/2` | `[:eclipse, :parser, :feed]` with `%{bytes: byte_size(data), events: length(events)}` |
| Middleware chain latency | In `Chain.run/2` wrapping the reduce | `[:eclipse, :middleware, :chain]` with `%{duration_us: <monotonic diff>}` |
| BT tick duration | In `BT.Loop.handle_info({:eclipse_event, :eclipse_prompt, ...})` around `Engine.tick/3` | `[:eclipse, :bt, :tick]` with `%{duration_us: diff, plan_size: length(plan)}` |
| CommandQueue depth | In `CommandQueue.handle_info({:eclipse_event, :eclipse_prompt, ...})` before `process_all_ready/2` | `[:eclipse, :command_queue, :depth]` with per-type depth |

**Aggregation:** Attach a `Telemetry.Metrics`-compatible handler or a simple `Eclipse.Telemetry.Aggregator` GenServer via `:telemetry.attach_many/4`. The aggregator keeps rolling windows in its state (ETS or GenServer state — ETS preferred for concurrent reads). The aggregator is the only component that does non-trivial work per telemetry event; the `execute/3` calls on the hot path are fire-and-forget from the telemetry library's perspective.

**Hot-path safety rule:** Never attach a telemetry handler that does GenServer calls, ETS writes under a lock, or file IO inside the handler function. Keep handlers to ETS counter updates (`ets:update_counter/3`) or `send/2` to an aggregator.

### 5. Debug Tap — Subscription Model

**Recommended: a dedicated `:eclipse_debug_tap` PubSub topic, not a middleware stage.**

Rationale:
- A middleware stage at high priority adds a `Chain.run/2` function call per segment per connection even when no debug client is attached. The overhead is small but present.
- A PubSub topic with zero subscribers is a `Registry.dispatch/3` call that immediately returns — essentially free.
- The existing `:eclipse_prompt` publication in `ConnectionHandler` demonstrates the pattern is already in use on the hot path (lines 232-244 of `connection_handler.ex`), with a `Process.whereis(Eclipse.PluginRegistry)` guard for test environments.

**What to publish:** After `Chain.run/2` in both `run_chain_and_emit/3` and `run_client_chain_and_emit/3`, publish `{:eclipse_debug_tap, %{conn_pid: pid, seg: final_seg, direction: :server | :client}}`. The segment carries its gag/replace flags in `seg.flags` and `seg.raw_text` so the subscriber sees the post-chain state.

**Subscription:** A session inspector process (e.g. `Eclipse.SessionInspector`) subscribes to `:eclipse_debug_tap` and `:eclipse_prompt` and surfaces the stream over a named port or via a GMCP `Eclipse.Debug.*` response. The inspector is a plain GenServer; it starts/stops on demand without touching `ConnectionHandler`.

**Note on the PubSub topic naming:** `:eclipse_debug_tap` is a framework-reserved `:eclipse_*` topic. Add it to `Eclipse.Events.reserved_topics/0` and document it. Plugin authors must not publish to it.

### 6. GMCP Control Channel — Plugin Shape

The existing `Eclipse.Plugins.Ping` (`plugins/ping.ex`) is the canonical pattern. Every control-channel command follows this exact shape:

```
oc_match({:gmcp, "Eclipse.Control.<Command>"}, :client, :gag)
def on_<command>(_captures, seg, conn_pid, state) do
  # read seg.body for params
  # construct reply segment via Segment.gmcp("Eclipse.Control.<CommandReply>", payload, :server)
  # ConnectionHandler.inject(conn_pid, reply)
  {:ok, state}
end
```

**Specific commands and shapes:**

- `Eclipse.Control.Status {}` → reply `Eclipse.Control.StatusReply {version, plugins, uptime, conn_pid_string}`. Plugin reads `PluginManager.list_plugins()` and `System.system_time/1`.
- `Eclipse.Control.Reload {"plugin": "Eclipse.Plugins.CommandQueue"}` → reply `Eclipse.Control.ReloadReply {ok: true/false, error: nil | string}`. Plugin calls `Eclipse.PluginManager.reload/1`. The plugin name comes from `seg.body["plugin"]` — kept as a binary, resolved via `Module.concat/1` + `Code.ensure_loaded/1` before passing to PluginManager (never `String.to_atom/1` on GMCP input).
- `Eclipse.Control.ListTriggers {}` → reply `Eclipse.Control.ListTriggersReply {triggers: [...]}`. Plugin reads `Eclipse.Triggers.all_for_source/2` for all six buckets, serializes to JSON-safe maps.

**Host module:** `Eclipse.Plugins.Control` — a single plugin module containing all three `oc_match` decorators and their handlers. Loaded as a framework-shipped plugin alongside Ping and CommandQueue.

---

## New vs. Modified Components

| Component | Status | Notes |
|---|---|---|
| `Eclipse.SessionCapture` | NEW GenServer | Owns file handles; receives async messages from ConnectionHandler |
| `Eclipse.ReplayTransport` | NEW Transport impl | Fake `Eclipse.Transport` for replay |
| `Eclipse.ReplayDriver` | NEW GenServer | Orchestrates replay; compares segments |
| `Eclipse.Plugins.Control` | NEW Plugin | GMCP control channel (Status/Reload/ListTriggers) |
| `Eclipse.SessionInspector` | NEW GenServer | Debug tap subscriber; on-demand |
| `Eclipse.Telemetry.Aggregator` | NEW GenServer | Attaches to `:telemetry`, maintains rolling windows |
| `Eclipse.ConnectionHandler` | MODIFIED | Add `capture_sink` field; publish `:eclipse_debug_tap`; add `:telemetry.execute` calls |
| `Eclipse.BT.Loop` | MODIFIED | Add `:telemetry.execute` around `Engine.tick/3` |
| `Eclipse.Plugins.CommandQueue` | MODIFIED | Add `:telemetry.execute` for queue depth |
| `Eclipse.Middleware.Chain` | MODIFIED | Add `:telemetry.execute` for chain latency |
| `Eclipse.Events` | MODIFIED | Add `:eclipse_debug_tap` to `reserved_topics/0` |
| `Eclipse.Application` | MODIFIED | Add `Eclipse.SessionCapture`, `Eclipse.Telemetry.Aggregator` to supervision tree |
| `mix eclipse.gen.plugin` | NEW Mix Task | Scaffold generator — compile-time only, no runtime component |

---

## Data Flow — New Features

### Session Capture Flow

```
{:tcp, socket, data}
    → TelnetParser.feed/2 → {new_parser, events}
    → send(state.capture_sink, {:session_capture, :server, events})   [async, non-blocking]
    → process_server_events(events, state) → segments
    → Chain.run(server_chain, seg)
    → encode_with_terminator/1 → transport.send/2

Eclipse.SessionCapture (separate process):
    receive {:session_capture, direction, events}
        → serialize to log file (timestamp + direction + events)
```

### Debug Tap Flow

```
Chain.run(server_chain, seg) → final_seg
    → if Process.whereis(Eclipse.PluginRegistry) do
        try do
          Eclipse.Events.publish(:eclipse_debug_tap, %{conn_pid, seg: final_seg, direction: :server})
        rescue e -> Logger.debug(...)
        end
      end
    → Segment.gagged?/1 → encode → send

Eclipse.SessionInspector (subscriber):
    receive {:eclipse_event, :eclipse_debug_tap, %{conn_pid, seg, direction}}
        → buffer/surface to client
```

### GMCP Control Channel Flow

```
Mudlet --[GMCP Eclipse.Control.Status {}]--> proxy
    client_parser → process_client_events → %Segment{type: :gmcp, source: :client}
    → client_chain → TriggerDispatcher → Eclipse.Plugins.Control.on_status/4
        → read plugin list, format payload
        → Segment.gmcp("Eclipse.Control.StatusReply", payload, :server)
        → ConnectionHandler.inject(conn_pid, reply_seg)
Mudlet <--[GMCP Eclipse.Control.StatusReply {...}]-- proxy
```

---

## Suggested Build Order

Dependencies determine order. Each group can be parallelized within itself.

**Group 1 — Hot-path hardening (no new components, unblock everything else)**
- Chunk-wise telnet text scanning fix
- `__eclipse_config__/0` default injection
- Cross-kind `{owner, id}` collision detection
- `process_server_events/2` crash containment
- GMCP property tests

These are in-place modifications to existing modules. They have no dependencies and do not block other groups. Ship first to stabilize the foundation.

**Group 2 — Telemetry (instrumentation before adding new features)**
- `Eclipse.Telemetry.Aggregator` GenServer + supervision tree entry
- `:telemetry.execute/3` calls in `ConnectionHandler`, `Chain`, `BT.Loop`, `CommandQueue`
- Add `:telemetry` to `mix.exs` (it ships with OTP 21+ but explicit dependency is conventional)

Telemetry is low-risk and provides observability for the rest of the build. No new abstractions; just measurement calls in existing paths.

**Group 3 — GMCP Control Channel (builds only on existing patterns)**
- `Eclipse.Plugins.Control` plugin (Ping pattern × 3 commands)
- Add to framework plugin autoload in `Application`

This is the simplest new component — it is a pure plugin with no new infrastructure. Validates the GMCP-only control channel decision before building more complex tooling.

**Group 4 — Debug Tap (requires Group 1 for stable hot path)**
- Add `:eclipse_debug_tap` to `Events.reserved_topics/0`
- Publish from `run_chain_and_emit/3` and `run_client_chain_and_emit/3` in `ConnectionHandler`
- `Eclipse.SessionInspector` GenServer (start on demand, not in supervision tree by default)

**Group 5 — Session Capture (independent of Groups 3, 4)**
- `Eclipse.SessionCapture` GenServer + supervision tree entry
- Add `capture_sink` field to `ConnectionHandler` state + `send/2` after `TelnetParser.feed/2`
- Log format design (timestamp, direction, event list, JSON or term_to_binary)

**Group 6 — Replay + Divergence Detection (requires Group 5)**
- `Eclipse.ReplayTransport` (Transport behaviour implementation)
- `Eclipse.ReplayDriver` GenServer
- Divergence comparison logic (segment list diff)
- ExUnit fixture module `Eclipse.ReplayFixture`
- CMB-10, CMB-11 test coverage

**Group 7 — Plugin Author DX (can proceed in parallel with Groups 4-6)**
- `mix eclipse.gen.plugin` scaffold task
- `@spec` pass on public surface
- Plugin author guide + README

---

## Anti-Patterns to Avoid

### Anti-Pattern 1: GenServer Call on the Capture Path

**What people do:** Route capture data through `Eclipse.SessionCapture.capture(events)` as a `GenServer.call/2`.
**Why it's wrong:** `GenServer.call` blocks the `ConnectionHandler` process until `SessionCapture` acknowledges. Under disk pressure or a slow filesystem, this adds latency to every TCP delivery.
**Do this instead:** `send(state.capture_sink, {:session_capture, direction, events})` — async, non-blocking. `ConnectionHandler` never waits for disk IO.

### Anti-Pattern 2: Tapping Before TelnetParser (Raw Byte Capture)

**What people do:** Add a capture tap before `TelnetParser.feed/2` to capture "raw" bytes.
**Why it's wrong:** For MCCP2-compressed sessions, bytes before the parser are compressed. A replay would need to reproduce the zlib state, the exact MCCP2 SB/SE negotiation sequence, and handle the mid-packet compression activation boundary — the same complexity the existing parser handles. The parsed event list is unambiguously replayable.
**Do this instead:** Tap the event list from `TelnetParser.feed/2`. The event types are stable and fully describe the session content.

### Anti-Pattern 3: Middleware Stage for the Debug Tap

**What people do:** Add a high-priority `Eclipse.Middleware.DebugTap` that runs on every segment.
**Why it's wrong:** The middleware runs for every segment even when no debug client is attached — there is no "is anyone listening?" check in the middleware protocol. A no-op middleware stage adds a function call per segment per connection permanently.
**Do this instead:** A PubSub topic with zero subscribers is a single `Registry.dispatch/3` call that iterates an empty list and returns. Cost is lower than a middleware stage call when no subscriber is present.

### Anti-Pattern 4: String.to_atom/1 on GMCP Control Channel Input

**What people do:** `Module.concat([String.to_atom(seg.body["plugin"])])` to resolve a plugin module from a GMCP reload command.
**Why it's wrong:** GMCP body values are untrusted binary strings from the network. `String.to_atom/1` on unbounded input grows the atom table without limit and can crash the BEAM when the atom limit (~1M atoms) is reached.
**Do this instead:** `String.to_existing_atom/1` inside a `rescue` block, or maintain an allow-list of reloadable modules. For the `Eclipse.Control.Reload` handler, only allow atoms that are already loaded modules: `Code.ensure_loaded(Module.concat([plugin_name]))` and reject if `{:error, _}`.

### Anti-Pattern 5: Telemetry Handlers That Block

**What people do:** Attach a telemetry handler that calls `GenServer.call(Aggregator, {:record, measurement})` synchronously.
**Why it's wrong:** The handler runs in the `ConnectionHandler` process (or `BT.Loop` process), blocking the caller until `Aggregator` responds. Under load, this is equivalent to adding a GenServer hop to the hot path.
**Do this instead:** Telemetry handlers should write to ETS counters directly (`ets:update_counter/3` is atomic and returns immediately) or `send/2` to an aggregator. Never `GenServer.call` from a telemetry handler attached to the hot path.

---

## Supervision Tree — After v2.0

```
Eclipse.Supervisor (one_for_one)
  ├── Eclipse.PluginRegistry
  ├── Eclipse.EventRegistry
  ├── Eclipse.PluginSupervisor
  ├── Eclipse.PluginManager
  ├── Eclipse.Middleware.TriggerDispatcher
  ├── Eclipse.Timers
  ├── Eclipse.BT.Loop
  ├── Eclipse.SessionCapture          ← NEW (v2.0)
  ├── Eclipse.Telemetry.Aggregator    ← NEW (v2.0)
  └── Eclipse.Listener
  [dev only] Eclipse.FileWatcher
```

`Eclipse.SessionInspector` is NOT in the permanent supervision tree — it starts on demand (e.g., via a GMCP `Eclipse.Debug.Start` command handled by a control channel plugin, or from an ExUnit setup block). It is a `Task` or a simple GenServer started by `start_link/0` and supervised transiently.

---

## Sources

- Direct codebase reading: `lib/eclipse/connection_handler.ex`, `lib/eclipse/transport.ex`, `lib/eclipse/telnet_parser.ex`, `lib/eclipse/events.ex`, `lib/eclipse/middleware.ex`, `lib/eclipse/middleware/trigger_dispatcher.ex`, `lib/eclipse/bt/loop.ex`, `lib/eclipse/plugins/ping.ex`, `lib/eclipse/plugins/command_queue.ex`, `lib/eclipse/application.ex`, `lib/eclipse/segment.ex`
- Project context: `.planning/PROJECT.md`
- CLAUDE.md invariants section (hot-path, ETS layout, timer/cancellation, telnet/wire protocol invariants)

---
*Architecture research for: Eclipse v2.0 Developer Tooling*
*Researched: 2026-06-10*
