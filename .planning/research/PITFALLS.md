# Pitfalls Research

**Domain:** Developer tooling additions to a latency-sensitive Elixir/OTP MUD proxy
**Researched:** 2026-06-10
**Confidence:** HIGH

## Critical Pitfalls

### Pitfall 1: Synchronous File Writes on the Hot Path (Recording-Induced Latency)

**What goes wrong:**
A naively implemented session recorder calls `File.write!/2` or `IO.binwrite/2` inside the ConnectionHandler process — the same process that runs the trigger chain, segment dispatch, and socket I/O. Every server packet now blocks until the OS fsync or kernel buffer flush returns. At combat frequency (30–60 prompts/minute with GMCP on every line), each write adds OS syscall latency directly to the proxy round-trip.

**Why it happens:**
The `process_server_events/2` path is a private function called synchronously inside `handle_info({:tcp, socket, data}, state)`. Developers adding recording drop a `File.write!` call there because it is the obvious place where all decoded segments are available — and in testing against a local mock server, the latency is invisible. The IO bottleneck only surfaces under real Aetolia traffic with MCCP2.

**How to avoid:**
Never write to disk inside ConnectionHandler. Use a dedicated recorder GenServer that owns the file handle. Deliver events to it with `send/2` (async, fire-and-forget). The recorder process serialises all disk writes without blocking any connection. Structure the message as a pre-serialised binary (`Jason.encode!/1` or `term_to_binary/1`) so serialisation cost also leaves the hot path.

**Warning signs:**
- `Process.info(conn_pid, :message_queue_len)` grows under load (the recorder is slower than events arrive — different problem but same shape).
- `:telemetry` span for the `ConnectionHandler` segment-dispatch event shows p99 spikes that correlate with packet arrival rather than trigger complexity.
- Adding `{:active, :once}` re-arm latency measurements shows jitter even when trigger chain is trivially short.

**Phase to address:**
Session capture phase (CMB-09). The file-write-off-hot-path contract must be established in the design — not retrofitted after the recorder is wired in.

---

### Pitfall 2: Large Binary Copies Pinning 64KB+ Buffers via Sub-Binary References

**What goes wrong:**
BEAM's binary heap uses a 64-byte threshold: binaries at or above 64 bytes are stored on the shared heap as "refc binaries" (reference-counted). Any sub-binary or binary match that references a byte range inside a large binary keeps the ENTIRE original binary alive until all sub-binaries referencing it are GC'd. A session recorder that captures `raw_data` from `{:tcp, socket, data}` (a full TCP segment, potentially 8–64KB) and stores it in a struct field or ETS row pins the full TCP buffer in memory for as long as that record lives. Replaying 30 minutes of session data can mean tens of thousands of these pinned blobs — GC pressure manifests as BEAM scheduler stalls.

**Why it happens:**
Elixir binary pattern matching (`<<prefix::binary-size(n), rest::binary>>`) is O(1) by design — it creates sub-binary references, not copies. This is excellent for parsing but means any sub-binary you store keeps the parent alive. The `Eclipse.TelnetParser` emits `{:text, text}` where `text` is typically a sub-binary of the `decompressed` binary produced by `:zlib.inflate`. If a recorder captures `seg.raw_text` without copying it, it pins the zlib output buffer.

**How to avoid:**
Force a heap copy with `:binary.copy/1` on any binary that will outlive the parsing pipeline (i.e., any binary stored in ETS, sent to a recorder GenServer, or written to a replay log). Apply this at the recorder boundary, not inside the parser. Add a linter note in the recorder module: "All binaries stored from segment fields must be `:binary.copy/1`-wrapped."

**Warning signs:**
- `:erlang.memory(:binary)` grows monotonically during a session recording, does not shrink on GC cycles.
- `:erlang.process_info(conn_pid, :binary)` returns large binary counts held by ConnectionHandler even minutes after parsing.
- Liveness check: `:recon.bin_leak/1` (or manual `:erlang.process_info(pid, {:garbage_collection_info, ...})`) shows many refc binaries with ref count > 1 pointing at the same backing store.

**Phase to address:**
Session capture phase (CMB-09). Document the `:binary.copy/1` contract in the recorder module and enforce it in code review.

---

### Pitfall 3: Replay Non-Determinism from Wall-Clock and Monotonic Timers

**What goes wrong:**
Replay replays segment sequences through the trigger chain and BT engine, but several parts of the live system use `System.monotonic_time/0` or `System.os_time/0` as part of their decision logic. The BT.Loop's `:eclipse_bt_segments` ETS row stores `inserted_at = System.monotonic_time()` for tie-breaking. The Eclipse.Timers GenServer fires real `Process.send_after` timers. CommandQueue echo-sentinel tracking computes elapsed time for timeout checks. Any of these mean a replay run produces different trigger matches, different BT tick orderings, and different command dispatch than the live session — making the replay useless as a regression tool.

**Why it happens:**
The live system is time-dependent by design (timeouts, balance timers, prompt intervals). Developers treat replay as "feed the same bytes back in" without accounting for all the system clocks that affect output. The `System.monotonic_time()` tie-breaker in `BT.Loop.handle_call({:register_segment, ...})` is an invisible dependency — it looks like metadata but affects tree composition order when two segments register at the "same" priority.

**How to avoid:**
- Replay harness must inject a virtual clock interface. All time-dependent operations must go through a single module (e.g., `Eclipse.Clock`) with a configurable backend: `System.monotonic_time()` in production, a deterministic counter in replay.
- `Eclipse.Timers` must accept a configurable timer backend so replay can advance the virtual clock and fire timers explicitly rather than waiting for real wallclock.
- BT.Loop `inserted_at` should use the clock abstraction. In replay, registration order is fixed so tie-breaking by monotonic time produces stable results only if the clock returns the same sequence.
- Document the constraint: replay is deterministic only when all time sources are virtualised AND segment delivery uses the recorded inter-packet spacing (or an explicit "advance-time-to" API).

**Warning signs:**
- Replay run produces divergence on the first tick even for trivially simple routes.
- Two replay runs of the same log produce different plans.
- Unit tests that replay a two-segment log fail intermittently (flicker) because `System.monotonic_time()` gives different orderings.

**Phase to address:**
Log replay phase (CMB-10). The clock abstraction must be designed before replay is implemented, not added later as a patch.

---

### Pitfall 4: Divergence Detection False Positives from Non-Deterministic GMCP Fields

**What goes wrong:**
A divergence detector compares the segment stream from a replay run against the recorded gold-standard stream. GMCP payloads contain session-specific timestamps, server-generated IDs, and in Aetolia specifically: `Comm.Channel.Text` messages contain `epoch` fields, `Room.Info` contains a `details` map with server-assigned `id` fields, `Char.Login` contains session tokens, and ping/heartbeat GMCP packages contain server-time values. Diffing raw bodies produces hundreds of false-positive divergences for every real behavioural difference.

**Why it happens:**
Developers write a naive diff that checks `seg.body == recorded.body`. This works for static game data (room descriptions, affliction lists) but fails for anything the server freshly generates per-session. Aetolia is particularly noisy because nearly every `Comm.*` package has an `epoch` field and most `Char.*` packages include session-scoped tokens.

**How to avoid:**
The divergence detector must use a configurable ignore-list of GMCP key paths that are known to be session-specific. At minimum: `["epoch", "id", "timestamp", "token", "session"]` as leaf keys in any GMCP body. Provide a mechanism to add game-specific ignore rules without changing the core diff logic. For the Eclipse control channel GMCP (v2.0 feature), proxy-generated timestamps in status responses must also be excluded from comparison. Consider normalising GMCP bodies through a redaction step before diffing rather than skipping keys at diff time — the redacted-then-diffed form is also safe to log without privacy concerns.

**Warning signs:**
- Every divergence report includes `epoch`-related differences even when the route behaved identically.
- A "clean replay" (replay of a session that worked correctly) reports 100% divergence.
- Divergence reports are discarded as noisy before any genuine behavioural regression is caught.

**Phase to address:**
Divergence detection phase (CMB-11). Design the ignore-list schema before writing the first diff algorithm.

---

### Pitfall 5: :telemetry Handlers Running Inline — Slow Handler Stalls the Hot Path

**What goes wrong:**
`:telemetry` in Elixir executes attached handler functions **synchronously in the calling process** at the `execute/3` or `span/3` call site. If a telemetry handler does anything slow — writes to a database, calls a GenServer synchronously, formats a complex map for logging, or does string-heavy IO — the handler stalls the process that emitted the event. For Eclipse, the critical call sites are inside ConnectionHandler (segment dispatch, GMCP parsing) and BT.Loop (prompt tick). A slow handler here adds latency to every MUD packet.

**Why it happens:**
`:telemetry`'s design is deliberately synchronous for predictability and to avoid message-ordering issues in the calling process. Developers attach handlers that "just log something" but use `Logger.info/1` with a complex `inspect/1` call that formats a large segment struct — this can take milliseconds per call. Or they attach handlers that forward to a metrics backend via a synchronous GenServer call.

**How to avoid:**
- All telemetry handlers attached to Eclipse hot-path events must be non-blocking. This means: no `GenServer.call`, no `File.write!`, no heavy `inspect/1` on large terms.
- Use `GenServer.cast` or `send/2` inside handlers to forward measurements to a dedicated metrics collector process.
- For ETS-backed metrics (counters, histograms), use `:ets.update_counter/3` (single BIF, lock-free for `:write_concurrency` tables) as the entire handler body.
- Benchmark handler cost: attach a `System.monotonic_time/0` before and after each handler in dev mode. Any handler taking >1µs average warrants review.
- On handler crash: `:telemetry` detaches the handler permanently after an unhandled exception. The hot path continues without metrics but the detachment is silent. Add a watchdog that re-attaches handlers after crashes, or structure handlers as supervised GenServers that reattach on restart.

**Warning signs:**
- `:telemetry` span for `[:eclipse, :connection, :segment]` reports p99 values far above the baseline (before telemetry was added).
- Scheduler utilisation rises after telemetry is enabled even under identical traffic load.
- Metrics stop arriving after the first error in a handler (handler silently detached).

**Phase to address:**
Telemetry instrumentation phase (v2.0 hot-path and telemetry). Document the "no blocking in handlers" rule in the telemetry module's `@moduledoc`.

---

### Pitfall 6: Debug Tap Filling Subscriber Mailboxes (Backpressure)

**What goes wrong:**
A debug tap publishes every decoded segment via PubSub (Registry dispatch) to subscribed inspector processes. At combat frequency, this is 30–60 prompts/min plus potentially hundreds of GMCP events/minute per Aetolia session. A subscriber that processes events slower than they arrive accumulates a growing mailbox. In the worst case the subscriber process is killed by OOM or becomes so backlogged that the developer's debug output is minutes behind live activity. More subtly: `Registry.dispatch/3` iterates all registered subscribers synchronously in the calling process (ConnectionHandler), so a very large subscriber count adds iteration cost on the hot path.

**Why it happens:**
PubSub is fire-and-forget by design. The publisher has no visibility into subscriber mailbox depth. Developers add a debug inspector during a session and forget it's running; after a combat session the inspector's mailbox holds 50,000 unprocessed events consuming tens of MB.

**How to avoid:**
- Debug tap subscribers must implement explicit mailbox-depth gating. On each `handle_info({:eclipse_event, :eclipse_tap, seg}, state)`, check `Process.info(self(), :message_queue_len)` before processing. If the queue exceeds a threshold (e.g., 500), drop events and emit a single warning log.
- Alternatively, use a bounded GenServer with `handle_info` that calls `flush_overflow/1` on the mailbox — drain all tap events in one pass but only display the most recent N.
- The tap subscription must be opt-in and must not be a default subscription in any production plugin. Gated behind a runtime toggle (GMCP control channel `Eclipse.Debug.TapEnable`).
- Limit Registry dispatch cost: the debug tap subscription key must be separate from any high-frequency event key (e.g., `:eclipse_tap` not `:eclipse_prompt`) so disabling the tap is as simple as unsubscribing from one Registry key.

**Warning signs:**
- Debug inspector output is visually behind the current game state by seconds or minutes.
- `Process.info(inspector_pid, :message_queue_len)` returns values in the thousands.
- ConnectionHandler's `handle_info` runtime (via `:telemetry`) increases after enabling the tap — indicates the Registry dispatch loop over subscribers is taking measurable time.

**Phase to address:**
Session inspector / debug tap phase (v2.0). Design the bounded subscriber pattern before implementation.

---

### Pitfall 7: Binary Parser Optimisation Losing IAC Edge Cases

**What goes wrong:**
The v2.0 milestone includes a chunk-wise telnet text scanning optimisation (replacing the current byte-by-byte FSM walk for the common case of non-IAC text). Developers optimise the common case (pure text runs) but introduce a regression in the IAC handling paths: escaped IAC (`0xFF 0xFF`), subnegotiation boundary detection (`IAC SB ... IAC SE`), MCCP2 activation mid-packet, or the `buf` carry-over for partial IAC sequences at TCP packet boundaries. These regressions are silent — the proxy works correctly for sessions without these events but breaks on Aetolia sessions that use GMCP heavily.

**Why it happens:**
The optimised path typically processes bytes in chunks using binary pattern matching (`<<head::binary-size(n), 0xFF, rest::binary>>`). The split is done to find the next IAC byte. The edge cases are: (1) `0xFF 0xFF` (IAC IAC, escaped literal 0xFF) must not be treated as an IAC command start; (2) a TCP packet that ends mid-IAC (e.g., just `0xFF`) must be buffered in `buf` and resumed on the next packet; (3) MCCP2 activation mid-packet means the remaining bytes AFTER `SB MCCP2 SE` are zlib-compressed and cannot be passed to the chunk scanner. The existing property-test suite (`StreamData`) covers these — skipping or weakening the tests to land the optimisation is the specific failure mode.

**How to avoid:**
- Run the full property-test suite (`StreamData` tests in `test/eclipse/telnet_parser_test.exs`) against the optimised parser before merging. No test-skip markers.
- The chunk scanner must route ANY byte ≥ `0xF0` (or specifically `0xFF` IAC) to the existing FSM path. The optimisation is purely for the prefix of non-IAC bytes.
- Preserve the `buf` field semantics exactly: the carry buffer must be pre-pended to every incoming `data` binary before chunk scanning. Optimisations that reset `buf` only at IAC boundaries will silently drop partial commands at TCP packet edges.
- Add a specific test: feed the optimised parser the same byte sequence as the original parser on a recording of an Aetolia GMCP-heavy session. Outputs must be identical.

**Warning signs:**
- GMCP events stop arriving in production after the optimisation ships.
- Mudlet sees double-character output (IAC IAC being decoded as text instead of escaped).
- The proxy crashes on `SB MCCP2 SE` mid-packet (zlib inflate is passed non-compressed bytes after the activation boundary).
- Existing `StreamData` property tests that previously passed now report shrunk failure cases.

**Phase to address:**
Hot-path hardening phase (v2.0). The property tests must run as a gate in CI — not a manual check.

---

### Pitfall 8: Capture Privacy — Passwords in the Client Stream

**What goes wrong:**
A session recorder that captures the full bidirectional stream records client-direction bytes verbatim. When Aetolia (and most MUDs) prompt for a password, they send `IAC WILL ECHO` to signal "stop echoing client input." The client (Mudlet) suppresses local echo, but the bytes the user types are still sent to the server — and the proxy proxy both directions. A capture that records the `:client` direction captures the password in plaintext. Replay logs stored on disk or shared with other developers then expose credentials.

**Why it happens:**
The `process_client_events` path in ConnectionHandler processes client telnet events the same way regardless of ECHO negotiation state. The ECHO option state (`IAC WILL ECHO` / `IAC WONT ECHO`) is handled by the client's display, not by the proxy's record/forward logic. The proxy currently does not track ECHO state at all — it has no reason to during normal operation.

**How to avoid:**
- The session recorder must track `IAC WILL ECHO` / `IAC WONT ECHO` server-direction commands. While the server has WILL ECHO active, client-direction `:line` segments must be replaced with a redaction sentinel (`"<PASSWORD REDACTED>"`) in the recorded log.
- This state must be maintained in the recorder process, not the parser, because the parser's job is to decode bytes, not make policy decisions.
- The recorder should default to redacting client-direction content when ECHO state is unknown (i.e., at session start before any negotiation is observed).
- GMCP control channel `Eclipse.Session.CaptureStart` response must include a `"redaction": true` field to confirm the recorder is running in safe mode.
- For replay, the redacted entries are treated as no-ops (the replay harness does not send them to the server, since replay runs against the route engine only, not a live server).

**Warning signs:**
- Developer shares a replay log file and it contains readable password strings.
- Recorded log shows client `:line` segments during a period where server sent `IAC WILL ECHO`.
- Unit tests for the recorder do not include an ECHO-negotiation scenario.

**Phase to address:**
Session capture phase (CMB-09). Privacy by default — the redaction logic must ship with the first capture implementation, not added as a follow-on.

---

### Pitfall 9: Replay Command Echo Sentinel Expecting Live Server Responses

**What goes wrong:**
The CommandQueue uses echo-sentinel tracking to confirm a command reached the MUD server: it sends `"echo [sentinel_start]"` and `"echo [sentinel_tag]"` via `ConnectionHandler.inject/2` and waits for the server to echo them back via a `:line` trigger match. During replay, there is no live server. If replay feeds the route engine and allows it to dispatch to CommandQueue, the queue fires sentinel-wrapped commands but never receives the echo acknowledgement — the queue FSM stays in `:sending`, the BT tick sees all queue types blocked, and the replay stalls on the first combat command indefinitely.

**Why it happens:**
CMB-09..11 replay is intended to test route behaviour (does the BT tree make the right decisions?) not command delivery (does the MUD execute the command?). But CommandQueue's sentinel mechanism is deeply coupled to the live server's echo response. Developers assume the replay harness replaces only the segment feed, not realising that CommandQueue's FSM is a second live-server dependency.

**How to avoid:**
The replay harness must either:
1. Disable CommandQueue's sentinel tracking during replay (use a replay-mode flag that makes the FSM transition immediately to `:ready` after dispatch, skipping the echo wait), OR
2. Intercept the `ConnectionHandler.inject/2` calls and feed the sentinel echo responses back as synthetic `:line` segments into the trigger chain — simulating the server echo without a live connection.

Option 1 is simpler but means replay does not exercise sentinel timing logic. Option 2 is more faithful but requires the harness to understand the sentinel format. Document the chosen approach explicitly in the replay harness `@moduledoc`. Do not silently skip the sentinel triggers — that would cause the replay's trigger chain to see sentinel lines that do not match any trigger (since they were never sent), causing spurious "unmatched line" divergences.

**Warning signs:**
- Replay runs stall after the first BT tick that dispatches a command.
- `CommandQueue.fsm` is stuck at `:sending` during replay.
- BT tick logs show every queue type blocked on the second tick.

**Phase to address:**
Log replay phase (CMB-10). Design the replay/CommandQueue interface in the same phase as the replay harness.

---

## Technical Debt Patterns

| Shortcut | Immediate Benefit | Long-term Cost | When Acceptable |
|----------|-------------------|----------------|-----------------|
| Inline `File.write!` in ConnectionHandler for quick capture | No extra GenServer to design | Every packet stalls on disk I/O; latency spikes in combat | Never |
| Attaching a synchronous `:telemetry` handler that calls `Logger.info` with `inspect(segment)` | Simple to implement | Adds milliseconds to hot path per segment; scheduler stalls under load | Never on hot path; acceptable on cold paths (plugin load events) |
| Recording raw TCP binaries without `:binary.copy/1` | Zero copy overhead at record time | Pins all zlib output buffers in memory for the session duration | Never for long-running sessions; acceptable for short unit-test captures |
| Diffing full GMCP bodies without session-key redaction | Simpler diff implementation | 100% false-positive rate; divergence detection becomes useless | Never in production; acceptable in isolated unit tests with static fixtures |
| Skipping `StreamData` property tests during hot-path parser work | Faster iteration | Silent regressions in IAC edge cases; GMCP stops working on live Aetolia | Never — property tests must be a CI gate |
| Debug tap always subscribed in production | No toggle logic to write | Constant Registry dispatch overhead; mailbox blowup risk | Never by default; opt-in only |

---

## Integration Gotchas

| Integration | Common Mistake | Correct Approach |
|-------------|----------------|------------------|
| `:telemetry` attach | Attaching in `Application.start/2` before telemetry is started; or attaching in `init/1` of a supervised process without a supervision-order guarantee | Attach handlers in `handle_continue/2` after all dependent processes are up; or use a dedicated `Eclipse.Telemetry` module started after `:telemetry` in the supervision tree |
| `:telemetry` span in ConnectionHandler | Wrapping the entire `handle_info({:tcp, socket, data}, state)` body in `:telemetry.span/3` | This makes the span cover socket re-arm (`:active, :once`) which inflates the measurement; wrap only the segment-dispatch section |
| GMCP control channel | Parsing GMCP package names with `String.to_atom/1` for routing in the control channel handler | Use `String.to_existing_atom/1` against an allow-list or keep as binaries; GMCP input is untrusted (atom-table safety invariant from CLAUDE.md) |
| Session recorder GenServer | Using a `:name` for the recorder that conflicts with plugin module names in the PluginRegistry | Use a dedicated name (e.g., `Eclipse.SessionRecorder`) outside the plugin namespace; or register under a distinct Registry key |
| Replay as ExUnit fixture | Calling `File.read!/1` in the test setup to load a large replay log — blocks the test runner | Use `:file.read_file/1` with `async: true` or pre-load the binary in `setup_all/1`; for large logs, stream via `File.stream!/1` |
| Debug tap GMCP channel | Sending decoded segment structs as GMCP bodies via `Jason.encode!/1` — large maps can cause encoding errors on non-serialisable terms (MapSet in `seg.flags`) | Normalise segments to plain maps before encoding: `Map.put(seg, :flags, MapSet.to_list(seg.flags))` |

---

## Performance Traps

| Trap | Symptoms | Prevention | When It Breaks |
|------|----------|------------|----------------|
| Recording-induced GC pressure from unpinned sub-binaries | `:erlang.memory(:binary)` grows linearly over session duration; eventual scheduler pauses | `:binary.copy/1` at all recorder capture points | Within minutes of a GMCP-heavy session with MCCP2 active |
| Debug tap Registry dispatch over many subscribers | ConnectionHandler `handle_info` latency increases linearly with subscriber count | Cap tap subscribers at 1 (inspector is singleton); use a dedicated tap Registry key with a max-registration guard | Noticeable at 3+ simultaneous debug clients; severe at 10+ |
| `:telemetry` span on every segment | Handler cost multiplied by segment frequency (hundreds/minute) | Only span aggregate boundaries (per-packet, not per-segment); use `:telemetry.execute/3` not `span/3` for hot-path events | From first production session; more visible under combat load |
| Replay log stored as `term_to_binary` without compression | Replay files are 3–10x the size of MCCP2-compressed sessions | Use `:zlib.compress/1` on the replay log or store in JSON Lines format | At ~30 minutes of recorded session (~50MB uncompressed) |
| Scaffold generator loading all plugin modules at code-generation time | `mix eclipse.gen.plugin` startup is slow because it loads the full application | Generator should be a pure text-template task with no application start | Noticeable the first time; worsens as plugin count grows |

---

## Security Mistakes

| Mistake | Risk | Prevention |
|---------|------|------------|
| Recording client-direction `:line` segments during IAC WILL ECHO without redaction | Passwords stored in plaintext in replay logs; if logs are shared or uploaded, credential exposure | Track ECHO state in recorder; replace client lines during ECHO-suppressed periods with `"<REDACTED>"` sentinel |
| GMCP control channel accepting arbitrary `String.to_atom/1` on package names | Unbounded atom table growth → VM crash (this is an existing invariant from CLAUDE.md, now extended to the control channel) | Use `String.to_existing_atom/1` with a compile-time allow-list of valid Eclipse.* control packages |
| Replay logs checked into version control | Session data (character name, vitals, combat targets) visible to all repo contributors | Add `*.eclipselog` and `.planning/sessions/` to `.gitignore`; document in plugin author guide |
| Debug tap exposing GMCP bodies over the GMCP control channel | GMCP bodies may contain character stats, inventory, target information — sending to a non-local client is a game-data leak | Debug tap output must only be deliverable to the locally-connected Mudlet session (same client socket); never forward to a second GMCP subscriber on a different connection |

---

## UX Pitfalls (Plugin Author DX)

| Pitfall | Developer Impact | Better Approach |
|---------|-----------------|-----------------|
| Scaffold generator producing a plugin that crashes on first `eclipse_init/1` call due to missing `use Eclipse.Plugin` options | Developer spends 15 minutes debugging a generated file | Generator templates must be smoke-tested against the real plugin compiler in CI: `mix eclipse.gen.plugin Foo && mix compile` must succeed |
| `@spec` added to public surface but without Dialyzer in CI | Specs silently rot and mislead plugin authors who rely on them | Add `mix dialyzer` as a CI step at the same time as the `@spec` pass |
| Telemetry event names not documented in the plugin author guide | Plugin authors cannot observe framework events without reading source | Publish a `[:eclipse, :*]` event name reference table in the author guide with payload shapes |
| `mix eclipse.gen.plugin` generating module names that conflict with existing Eclipse.Plugins.* namespace | Silent overwrite of framework files if developer names a plugin `CommandQueue` | Generator must check for namespace conflicts and abort with a helpful error |

---

## "Looks Done But Isn't" Checklist

- [ ] **Session recorder:** Often missing ECHO-state tracking — verify that client lines during password entry are redacted before any log is written to disk.
- [ ] **Divergence detector:** Often missing GMCP session-key ignore rules — verify a "clean replay" of a recorded session reports zero divergences before testing any route changes.
- [ ] **:telemetry instrumentation:** Often missing handler-crash recovery — verify that killing a handler process and sending another event does not permanently lose metrics (handler reattaches).
- [ ] **Debug tap:** Often missing mailbox depth guard — verify that subscribing to the tap and blocking the inspector for 10 seconds does not cause ConnectionHandler to accumulate a backlog.
- [ ] **Replay harness:** Often missing CommandQueue sentinel mode — verify replay does not stall on the first tick that dispatches a command.
- [ ] **Binary optimisation:** Often missing `:binary.copy/1` at the parser→recorder boundary — verify `:erlang.memory(:binary)` after a 5-minute replay run is comparable to a non-recording run.
- [ ] **GMCP control channel:** Often missing atom-table safety on package name routing — verify `String.to_existing_atom/1` or binary routing is used, never `String.to_atom/1`.
- [ ] **Scaffold generator:** Often produces a module that compiles but crashes at runtime due to missing required opts — verify `mix eclipse.gen.plugin Foo && mix test` passes out of the box.

---

## Recovery Strategies

| Pitfall | Recovery Cost | Recovery Steps |
|---------|---------------|----------------|
| Synchronous write latency discovered post-ship | MEDIUM | Extract write call to async recorder GenServer; no API surface change; requires re-test under load |
| Binary ref leak discovered in production session | MEDIUM | Add `:binary.copy/1` at all capture points; restart the recorder GenServer (does not require connection restart) |
| Divergence detection emitting all false positives | LOW | Add GMCP ignore-key list; re-run detection against existing logs |
| :telemetry handler silently detached after crash | LOW | Add supervisor-managed handler reattachment; existing metrics gap is unrecoverable but future metrics resume |
| Debug tap mailbox blowup causing inspector crash | LOW | Inspector process restarts under supervisor; backlogged messages are lost; no connection impact |
| Password in replay log already committed | HIGH | Rotate credentials immediately; scrub git history with `git filter-repo`; treat all shared logs as compromised |
| CommandQueue stall during replay | LOW | Add replay-mode flag to CommandQueue; existing captures are not affected |

---

## Pitfall-to-Phase Mapping

| Pitfall | Prevention Phase | Verification |
|---------|------------------|--------------|
| Synchronous file writes on hot path | CMB-09 (Session capture) | Benchmark ConnectionHandler `handle_info` latency with and without recording active; must be within 5% |
| Sub-binary ref leaks | CMB-09 (Session capture) | `:erlang.memory(:binary)` after 5-minute recording session must not exceed 2x baseline |
| Replay non-determinism from wall-clock | CMB-10 (Log replay) | Two runs of the same log must produce identical segment-dispatch sequences |
| Divergence false positives from session-specific GMCP fields | CMB-11 (Divergence detection) | Clean replay of a captured session must report zero divergences |
| :telemetry inline handler blocking hot path | Telemetry phase (v2.0) | `mix bench` telemetry-enabled vs baseline must show ≤5µs per-segment overhead |
| Debug tap mailbox blowup | Session inspector phase (v2.0) | Inspector survival test: subscribe, block for 10s, verify ConnectionHandler is unaffected |
| Binary parser optimisation regressions | Hot-path hardening phase (v2.0) | All `StreamData` property tests must pass; no test-skip markers allowed |
| Password capture in client stream | CMB-09 (Session capture) | Unit test: recorder must emit `<REDACTED>` during IAC WILL ECHO window |
| Replay CommandQueue sentinel stall | CMB-10 (Log replay) | Replay harness test: BT route that dispatches a command must complete without stalling |

---

## Sources

- Direct reading of `lib/eclipse/connection_handler.ex` — hot-path architecture, segment dispatch flow, `process_server_events/2` and `process_client_events/2` structure
- Direct reading of `lib/eclipse/middleware/trigger_dispatcher.ex` — hot-path warning already documented for `{:replace, fn}` closures; extended to telemetry handlers
- Direct reading of `lib/eclipse/bt/loop.ex` — `System.monotonic_time()` in `inserted_at`; prompt-tick architecture; CommandQueue sentinel coupling
- Direct reading of `lib/eclipse/telnet_parser.ex` — sub-binary emission from `:zlib.inflate`; MCCP2 mid-packet activation
- Direct reading of `lib/eclipse/segment.ex` — `flags: MapSet.t()` (non-JSON-serialisable without normalisation)
- CLAUDE.md invariants — atom-table safety (`String.to_existing_atom/1`), hot-path process model (no GenServer hops), `:binary.copy` requirement already implied by the refc binary model
- Elixir/BEAM platform knowledge — `:telemetry` synchronous execution model (documented in the `:telemetry` hex package README and Erlang telemetry RFC); refc binary / sub-binary pinning behaviour (documented in BEAM internal documentation and Elixir binary guide)
- OTP `Registry.dispatch/3` semantics — synchronous iteration in calling process (Elixir Registry module source)

---
*Pitfalls research for: developer tooling additions to a latency-sensitive Elixir/OTP MUD proxy*
*Researched: 2026-06-10*
