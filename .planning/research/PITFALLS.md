# Domain Pitfalls

**Domain:** MUD proxy system (telnet proxy, plugin engine, combat automation)
**Project:** Eclipse (Elixir/OTP)
**Researched:** 2026-04-12

## Critical Pitfalls

Mistakes that cause rewrites, data corruption, or broken connections.

---

### Pitfall 1: MCCP2 Compression Boundary Corruption

**What goes wrong:** The MCCP2 (Mud Client Compression Protocol v2) handshake occurs mid-stream. The server sends `IAC SB MCCP2 IAC SE`, and the *very next byte* after `SE` is the start of the compressed stream. If the proxy consumes even one byte past `SE` before switching to decompression, the zlib stream is permanently corrupted. Conversely, if the proxy starts decompressing too early (before `SE`), the uncompressed subnegotiation bytes get fed to zlib, which also corrupts the stream.

**Why it happens:** The telnet parser processes bytes in a loop. When it encounters `IAC SE` ending the MCCP2 subnegotiation, the remaining bytes in the *same* `data_received` call are already compressed. A naive parser that finishes processing the full buffer before switching compression mode will feed compressed bytes to the uncompressed handler. The the reference proxy reference shows this exact pattern -- on detecting MCCP2 SE, it must immediately stop, switch compression state, and recursively call `data_received` on the remaining bytes (telnet.py lines 195-202).

**Consequences:** Unrecoverable connection corruption. The zlib decompressor gets out of sync, producing garbage. The only recovery is full disconnection and reconnection. In combat, this means death.

**Prevention:**
- Process the compression switch at the exact byte boundary, not at the end of the buffer.
- After detecting `IAC SB MCCP2 IAC SE`, immediately switch compression state and re-enter the parser with remaining bytes (`raw_data[i+1:]`).
- In Elixir, use a recursive approach: when the state machine detects the MCCP2 activation, return the remaining binary as "leftover" to be re-parsed through the decompression path.
- Write a test that sends `IAC SB MCCP2 IAC SE` concatenated with compressed data in a single TCP packet.

**Detection:** Garbled text appearing immediately after connection negotiation. The proxy renders unreadable binary instead of game text. If this only happens sometimes, suspect packet-boundary sensitivity.

**Phase:** Phase 1 (Core proxy). This must be correct from the start -- there is no "good enough" partial implementation.

---

### Pitfall 2: Telnet Line Splitting with Partial Reads and Interleaved IAC

**What goes wrong:** TCP delivers arbitrary byte boundaries. A single "line" of game text may arrive split across multiple `data_received` calls, or multiple lines may arrive in one call. Worse, telnet IAC sequences can be split across reads: the first read ends with `0xFF` (IAC), and the second starts with the command byte. If the parser resets state between reads, it treats `IAC` as a data byte and the command as text.

**Why it happens:** Developers test with local connections where TCP segments align nicely with server output. Real network conditions (especially through VPNs or high-latency links) produce arbitrary fragmentation. Additionally, ANSI color codes can be split mid-sequence across reads.

**Consequences:**
- Partial lines delivered to plugins, causing regex triggers to fail silently (they never match because they see half the line).
- IAC sequences misinterpreted as text data, potentially corrupting subnegotiations.
- ANSI escape sequences broken mid-code, producing visible escape characters in stripped text.
- Multi-line triggers (like the reference proxy's `@then.trigger` chains) time out because the first line was delivered without its continuation.

**Prevention:**
- Maintain a `leftover` buffer across `data_received` calls (the reference proxy does this at telnet.py lines 134-136, 218-219).
- The telnet state machine must persist between calls -- never reset to `DEFAULT` at the start of a new `data_received`.
- Buffer incomplete text until a line terminator (LF or GA/EOR prompt marker) arrives.
- In Elixir, use `:gen_tcp` with `{:packet, :raw}` or `{:active, :once}` and maintain parser state in the GenServer state.
- Track "incomplete text units" separately from complete ones (the reference proxy's `incomplete_text_unit` pattern at lines 103-109).
- Test with artificially fragmented byte streams: split every message at random byte offsets.

**Detection:** Intermittent trigger failures, especially on long lines or during high server output (combat). Triggers that work in testing but fail under load.

**Phase:** Phase 1 (Core proxy). The line splitter is the foundation everything else depends on.

---

### Pitfall 3: Plugin Crash Cascading Through Shared Pipeline State

**What goes wrong:** Eclipse's pipeline design has plugins seeing the (possibly modified) output of the previous plugin. If plugin B crashes while modifying a line, the pipeline state is inconsistent: plugin C may receive partially-modified data, or the line may be dropped entirely. Worse, if the pipeline uses mutable shared state (ETS), a crashed plugin may have written partial state updates that leave ETS in an inconsistent state.

**Why it happens:** The "chain of responsibility" pipeline pattern requires each link to either pass data through, modify it, or drop it. A crash during modification is ambiguous -- should the downstream plugins see the original data or nothing? OTP supervision will restart the crashed plugin, but the *current* pipeline invocation is already in progress.

**Consequences:**
- Missing game text: important lines (cure messages, kill messages) silently dropped.
- State desynchronization: ETS has half-written state that other plugins read, causing incorrect automation decisions.
- In combat: triage plugin crashes during an affliction update, leaves partial affliction state. Combat plugin reads stale state and makes wrong attack decision.

**Prevention:**
- Pipeline execution must use copy-on-write semantics: each plugin receives an immutable snapshot and returns a new version. If the plugin crashes, the original data passes through to the next plugin.
- Wrap each plugin's pipeline invocation in a `try/catch` (or use `Task.async` with timeout). On failure, log the error and pass the unmodified data downstream.
- ETS writes from plugins should be atomic: write to a staging table, then swap. Or use `:ets.insert` with complete records rather than field-by-field updates.
- Never let a plugin crash take down the pipeline process. The pipeline orchestrator must be separate from plugin processes.
- Implement a circuit breaker: if a plugin crashes N times in M seconds, temporarily bypass it.

**Detection:** Intermittent "missing lines" in client output. State drift that self-corrects after a few prompts (because the next good data overwrites the corrupted state).

**Phase:** Phase 2 (Plugin framework). Design the pipeline contract before writing any plugins.

---

### Pitfall 4: Hot Reload State Migration Failure

**What goes wrong:** Hot code reloading replaces module code, but process state (GenServer state, closures, ETS data) retains the old structure. If a plugin's state struct changes shape during reload, the GenServer crashes on the next call because pattern matching fails against the old-shaped state. Closures captured before reload still reference old function versions.

**Why it happens:** Erlang/OTP's hot code loading is designed for careful `code_change/3` callbacks. Elixir developers often skip implementing `code_change` properly, or don't realize that anonymous functions captured before the reload still reference the old module version. The the reference proxy reference shows how complex this is even in Python -- the reload system must walk the GC's referrer graph to replace old references with new ones (plugins/__init__.py lines 142-204), and it *still* has edge cases.

**Consequences:**
- GenServer crashes on the next message after reload, losing accumulated state.
- Old closures in ETS or process dictionaries silently call stale code.
- If the plugin was mid-combat, the crash loses affliction tracking state. The player has to manually re-assess their state.
- the reference proxy's approach (walking gc.get_referrers) is not available in the BEAM -- Erlang's hot code loading is module-granular, not object-granular.

**Prevention:**
- Use the Erlang hot code loading mechanism properly: implement `code_change/3` in every GenServer that holds plugin state.
- Store plugin state in a versioned format: `{version, state_data}`. On reload, the new module's init or code_change migrates old state to new format.
- Alternatively, separate "volatile" state (can be reconstructed from the game stream) from "persistent" state (configuration, settings). On reload, only persist the persistent state; volatile state rebuilds from the next few prompts/GMCP messages.
- Do NOT try to replace closures or function references. Instead, use module-qualified function calls (`Module.function/arity` via `apply/3`) so they naturally resolve to the new code.
- Test hot reload under load: reload plugins while processing a combat log.

**Detection:** Crashes immediately after saving a plugin file. State "resetting" after reload. Old behavior persisting despite code changes (stale closures).

**Phase:** Phase 3 (Hot reload). Must be designed before it's implemented -- retrofitting is very hard.

---

### Pitfall 5: Probabilistic State Space Explosion

**What goes wrong:** Combat tracking under imperfect information requires tracking multiple possible states simultaneously. The the reference proxy scuffle plugin uses probabilistic state spaces (probability.py) where each uncertain event splits the state into branches. Without pruning, the number of branches grows exponentially: N venoms with uncertain outcomes produce 2^N possible states.

**Why it happens:** In Aetolia, many effects are hidden or ambiguous. When an enemy applies a venom, you may not know which affliction it delivered (several venoms have dual effects depending on current state). Each ambiguity doubles the state space. the reference BT engine addresses this with a "strikeout" mechanism that prunes divergent branches, but this requires careful tuning.

**Consequences:**
- Memory consumption grows exponentially during prolonged combat.
- State queries (`P(affliction)`) become O(N) where N is the number of branches, causing latency in the combat decision loop.
- The system becomes unresponsive precisely when it's most needed -- during complex multi-person combat.
- the reference BT engine's branch/strikeout pattern (refbt-core timeline types.rs lines 131-187) shows how state management requires explicit branching and pruning.

**Prevention:**
- Cap the maximum number of state branches (32-64 is sane). When the cap is hit, collapse low-probability branches.
- Implement the reference BT engine's "strikeout" pattern: count how many times a branch diverges from observed reality, and prune branches with the most strikes.
- Coalesce equivalent states after each event (the reference proxy's `coalesce()` in probability.py lines 54-59) to merge branches that converged to the same state.
- Profile with realistic combat logs: 19-class combat with 3+ participants for 5+ minutes.
- Use ground truth (GMCP data, firstaid messages) as synchronization points that collapse branches.

**Detection:** Increasing latency during prolonged combat. Memory growth over a fight's duration. Combat decisions becoming slower as the fight progresses.

**Phase:** Phase 5+ (Combat/Tracker plugins). Design the state representation with pruning from day one.

---

### Pitfall 6: GMCP Parsing Assumes Well-Formed JSON

**What goes wrong:** GMCP subnegotiation carries a message name followed by optional JSON data, separated by a space. Parsers assume `json.loads()` will succeed on the data portion, but real MUD servers sometimes send: (a) GMCP messages with no data at all, (b) messages with malformed JSON (unquoted keys, trailing commas), (c) messages with nested strings containing unescaped characters, (d) messages where the "space separator" appears inside the message name.

**Why it happens:** GMCP is not a standardized protocol with a formal spec. Different MUD servers implement it slightly differently. Even within Aetolia, GMCP output has evolved over time. the reference proxy's GMCP parser (gmcp.py) has a bare try/except around `json.loads` (line 14), and silently discards parse errors -- meaning plugins never receive that data. Additionally, the parser splits on the first space (`split(" ", maxsplit=1)`) which is fragile if message names or data have unexpected formats.

**Consequences:**
- Silent data loss: GMCP messages that fail to parse are dropped, and downstream plugins never know they existed.
- State desynchronization: if `Char.Vitals` fails to parse once, the proxy's cached HP/mana is stale until the next successful parse.
- Subtle bugs: a GMCP message parses *partially* correctly (e.g., a nested object is truncated), and the plugin processes corrupt data.

**Prevention:**
- Handle the three GMCP message forms explicitly: (1) name-only (no data), (2) name + JSON object/array, (3) name + bare string (some servers send unquoted strings).
- When JSON parsing fails, log the raw bytes at debug level and emit a parse-failure event so plugins can handle it.
- Never silently swallow parse errors. A GMCP parse failure is a signal that should be investigated, not hidden.
- Validate GMCP data against expected schemas per message type, not just "is valid JSON."
- In Elixir, use `Jason.decode/1` which returns `{:ok, term} | {:error, reason}` -- handle both arms.

**Detection:** Missing room info updates, stale vitals display, player list not updating. Check debug logs for JSON parse errors.

**Phase:** Phase 1 (Core proxy). GMCP parsing is part of the transport layer.

---

## Moderate Pitfalls

---

### Pitfall 7: ETS as Shared State Creates Hidden Coupling and Memory Leaks

**What goes wrong:** ETS tables used for inter-plugin state sharing accumulate stale entries. A plugin writes player state to ETS, then the player logs off. If no plugin explicitly cleans up, the entry persists forever. Over hours of play, ETS tables grow with stale room data, disconnected player states, old combat data. Additionally, plugins that read ETS data create implicit coupling -- changing one plugin's ETS schema silently breaks other plugins.

**Prevention:**
- Define ETS schemas explicitly in a shared types module, not ad-hoc per plugin.
- Implement TTL-based eviction: entries have timestamps, a periodic sweep removes stale data.
- Use `:ets.select_delete/2` for bulk cleanup on state-change events (room change clears old room's entity cache).
- Consider `:ets.new(name, [:set, :public, {:write_concurrency, true}, {:read_concurrency, true}])` for concurrent access patterns.
- Document which plugins own which ETS tables. A plugin that creates a table is responsible for its cleanup.
- For cross-plugin data contracts, define Elixir structs/types, not raw tuples.

**Detection:** Gradual memory growth over multi-hour sessions. `:ets.info(table, :size)` shows ever-increasing counts.

**Phase:** Phase 2 (Plugin framework). ETS conventions must be established before plugins write to them.

---

### Pitfall 8: Client Disconnect Without Server Disconnect (and Vice Versa)

**What goes wrong:** The proxy has two independent connections: client-to-proxy and proxy-to-server. When one drops, the other doesn't necessarily drop. If the client disconnects (Mudlet crash, laptop sleep), the proxy must decide: keep the server connection alive (preserving game state) or disconnect from the server too. If it keeps the server connection, it must buffer or discard all incoming data. If a new client connects while the old server session is live, the proxy must replay the state.

**Prevention:**
- Define explicit connection lifecycle states: `{:disconnected, :negotiating, :connected, :suspended}`.
- When the client disconnects, transition to `:suspended` state. Buffer critical GMCP messages (vitals, room) but discard bulk text.
- When a new client connects, replay the last known state (room, vitals, active effects) via synthetic GMCP messages.
- Set a configurable timeout (e.g., 5 minutes) for suspended state. After timeout, disconnect from server.
- Handle the server disconnecting while the client is connected: send a clear error message to the client and attempt reconnection.
- Never leave socket processes orphaned. Supervision tree must link client and server connection processes appropriately.

**Detection:** "Phantom" connections: the proxy shows connected but the client shows disconnected. Or the game shows the character online but no proxy/client is running.

**Phase:** Phase 1 (Core proxy). Connection lifecycle is part of the core architecture.

---

### Pitfall 9: Combat Timing Sensitivity and Latency Introduction

**What goes wrong:** The proxy sits on the critical path between client and server. Every millisecond of processing latency is added to round-trip time. In combat, commands are prompt-driven: the prompt arrives, the system evaluates state, and sends the next command. If the proxy adds 50ms of processing (trigger evaluation, plugin pipeline, state updates), the character acts 50ms slower every prompt. Over a 30-second fight with prompts every 1-2 seconds, this compounds to multiple missed balance windows.

**Prevention:**
- Profile the full pipeline path: server data received -> decompression -> line splitting -> plugin pipeline -> client send. Measure each stage.
- The pipeline must be asynchronous for non-critical plugins. Only combat-critical plugins (triage, combat) run synchronously in the prompt path.
- Combat evaluation should happen in a dedicated process with precomputed state, not on-demand queries against ETS.
- Buffer non-critical processing (logging, highlighting) and execute after the critical command has been sent.
- Architecture: prompt arrives -> immediate state update + combat eval + command send -> THEN run secondary plugins (highlighters, loggers, UI updates).
- Batch ETS reads: read all needed state once at prompt time, evaluate, write results. Don't interleave reads and writes.

**Detection:** Measure time between receiving a prompt from the server and forwarding the automated command. If this exceeds 10ms consistently, investigate. Noticeable in combat as "sluggish" response.

**Phase:** Phase 1 (Architecture) + Phase 4 (Combat). The architecture must support fast-path/slow-path from the beginning, but the combat timing is refined later.

---

### Pitfall 10: Signal/Event Ordering Assumptions

**What goes wrong:** Plugins subscribe to events (GMCP updates, line matches, prompt signals). They implicitly assume ordering: "Room.Info arrives before Room.Players" or "affliction-added fires before prompt." But the PubSub/signal system delivers events in undefined order. If the triage plugin processes a cure event before the affliction-tracking plugin has processed the corresponding attack event, the cure removes an affliction that was never tracked.

**Why it happens:** the reference proxy's signal system (signals.py) explicitly states "The ordering of receiver notification is undefined" (line 108). Plugins written by different authors make different timing assumptions that happen to work by accident in one execution but fail in another.

**Prevention:**
- Define a processing order contract: GMCP is processed before line triggers, line triggers before prompt signals.
- Within a prompt cycle, all events are ordered: server data -> GMCP extraction -> line splitting -> trigger matching -> prompt signal -> combat evaluation.
- Use Elixir's process mailbox ordering guarantee: events sent to a plugin process arrive in order. Don't use arbitrary PubSub for order-dependent operations.
- For cross-plugin dependencies (tracker must update before triage reads), use explicit priority ordering in the pipeline, not event subscription.
- The pipeline itself enforces ordering. Events are for "fire and forget" notifications only.

**Detection:** Intermittent state inconsistencies that depend on which plugin processes data first. Bugs that appear/disappear based on system load.

**Phase:** Phase 2 (Plugin framework / Event system). The event contract must be specified before plugins are written.

---

### Pitfall 11: Telnet Option Negotiation State Machine Incompleteness

**What goes wrong:** Telnet option negotiation (`WILL/WONT/DO/DONT`) is a state machine with subtle rules: sending `DO` twice without receiving a response is a protocol violation that can cause infinite negotiation loops. The proxy must negotiate on behalf of both client and server, translating between them. If the proxy tells the server `DO GMCP` but the client doesn't support GMCP, the proxy must synthesize the GMCP channel internally.

**Prevention:**
- Track the negotiation state per option: `{:requested, :enabled, :disabled}`.
- Never send a request for an option already in the requested state.
- Implement the "Q Method" (RFC 1143) for telnet option negotiation to avoid loops.
- The proxy's server-side negotiation and client-side negotiation are independent state machines. The proxy translates between them.
- Time out option negotiations: if the server doesn't respond to `DO MCCP2` within 5 seconds, assume `WONT`.

**Detection:** Infinite loops of `WILL/DO` messages in the telnet stream. The connection stalling during negotiation. Options that should be enabled but aren't.

**Phase:** Phase 1 (Core proxy). Negotiation is part of connection establishment.

---

### Pitfall 12: Text Encoding Assumptions (Latin-1 vs UTF-8)

**What goes wrong:** MUD servers historically use Latin-1 (ISO-8859-1) encoding. Some modern MUDs send UTF-8. Some send a mix. The proxy receives raw bytes and must decide how to decode them. If it assumes UTF-8 and the server sends Latin-1, extended characters (accents, special symbols) produce decode errors. If it assumes Latin-1 and the server sends UTF-8 multi-byte characters, each byte is decoded individually, producing mojibake.

**Prevention:**
- Default to Latin-1 for MUD server connections (it's a strict superset of ASCII and never fails to decode).
- Allow configuration to specify UTF-8 for servers that support it.
- When decoding for regex/trigger matching, strip ANSI codes first, then decode. ANSI codes are always ASCII-safe.
- In Elixir, receive bytes as binaries (`:binary` mode), decode explicitly. Don't rely on String module's UTF-8 assumption for raw telnet data.
- Log decode failures rather than crashing. A single bad byte should not break the proxy.

**Detection:** Garbled character names (players with accented names), broken room descriptions, crash logs showing `UnicodeDecodeError` or Elixir string encoding errors.

**Phase:** Phase 1 (Core proxy). Encoding decisions affect every text-processing layer above.

---

## Minor Pitfalls

---

### Pitfall 13: Prompt Detection Ambiguity

**What goes wrong:** MUD prompts are not terminated by `\n` -- they end with `IAC GA` (Go Ahead) or `IAC EOR` (End of Record). If the proxy only splits on newlines, prompts are never delivered to the trigger system as separate units. Additionally, some MUDs send prompts without GA/EOR in certain contexts (login screen, editor mode).

**Prevention:**
- Treat `IAC GA` and `IAC EOR` as line terminators, not just `\n`.
- The data unit model should distinguish between "line" (newline-terminated), "prompt" (GA/EOR-terminated), and "partial" (neither, buffer for more data).
- Emit a distinct `prompt` event separate from `line` events so plugins can subscribe to prompt-driven evaluation.

**Detection:** Combat automation never fires because it's waiting for a "prompt" event that never comes.

**Phase:** Phase 1 (Core proxy).

---

### Pitfall 14: Regex Trigger Performance Under Load

**What goes wrong:** During combat, the server sends 20-50 lines per prompt cycle. Each line is matched against every active trigger. With 200+ triggers loaded across all plugins, that's 4,000-10,000 regex evaluations per prompt. Unoptimized regex patterns (especially those with backtracking) cause latency spikes.

**Prevention:**
- Pre-compile all regex patterns at plugin load time (Elixir's `:re.compile/2`).
- Use Elixir's NIF-based regex (Erlang `:re` module uses PCRE) which is fast but can still backtrack. Avoid `.*` patterns where possible.
- Consider a two-phase approach: fast prefix check (binary pattern match on first few bytes) before full regex.
- Disable triggers that aren't relevant to the current context (e.g., combat triggers disabled outside combat).
- Group triggers by type (combat, movement, communication) and only activate relevant groups.

**Detection:** Profile time spent in trigger matching per prompt cycle. If it exceeds 5ms, optimize.

**Phase:** Phase 2 (Plugin framework / Pattern matching).

---

### Pitfall 15: Behavior Tree JSON Schema Versioning

**What goes wrong:** Combat routes are stored as JSON behavior trees. As the BT engine evolves, node types are added or renamed. Old JSON files become incompatible with the new engine. Without schema versioning, loading an old route either crashes or silently produces wrong behavior (a renamed node type falls through to the default case).

**Prevention:**
- Include a `version` field in every BT JSON file.
- Implement migration functions: `v1_to_v2`, `v2_to_v3`, applied in sequence.
- Validate BT JSON against a schema before execution. Reject unknown node types loudly.
- Store BT definitions with their schema version in the file. Never assume "current version."

**Detection:** Routes that "stopped working" after an update. Silent fallthrough in node matching.

**Phase:** Phase 5+ (Combat route engine).

---

### Pitfall 16: Reconnection Logic Race Conditions

**What goes wrong:** When the server disconnects unexpectedly, the proxy should attempt reconnection. But reconnection must re-negotiate telnet options, re-enable MCCP2, re-send GMCP Core.Hello, and re-enable GMCP packages. If the proxy starts processing server data before negotiation completes, it may receive compressed data without having enabled decompression, or miss GMCP messages because the subscriptions weren't re-sent.

**Prevention:**
- Reconnection follows the same state machine as initial connection: `negotiating -> ready`.
- Buffer all server data during negotiation. Only deliver to the plugin pipeline once the connection is fully established.
- Re-send GMCP Core.Hello and Core.Supports.Set on reconnection, not just on first connect.
- Notify plugins of reconnection so they can re-request state (e.g., send `GMCP Char.Items.Inv` to repopulate inventory).

**Detection:** State missing after reconnection: no room info, no vitals, inventory empty until the player moves.

**Phase:** Phase 1 (Core proxy).

---

## Phase-Specific Warnings

| Phase Topic | Likely Pitfall | Mitigation |
|-------------|---------------|------------|
| Core telnet proxy | MCCP2 boundary corruption (#1), line splitting (#2), encoding (#12) | Extensive byte-level tests with captured real traffic. Test with fragmented packets. |
| Plugin framework | Pipeline crash isolation (#3), ETS coupling (#7), event ordering (#10) | Define pipeline contract (copy-on-write, timeout, bypass-on-crash) before writing plugins. |
| Hot reload system | State migration failure (#4), stale closures | Use module-qualified calls, version state, implement code_change/3 properly. |
| Combat/Triage | State space explosion (#5), timing sensitivity (#9) | Cap branch count, profile the prompt-to-command latency, use fast-path architecture. |
| GMCP handling | Parse failures (#6), reconnection (#16) | Handle all GMCP forms, validate schemas, log (never swallow) errors. |
| Pattern matching | Regex performance (#14), trigger ordering | Pre-compile, use context-based enable/disable, profile under load. |
| BT route engine | Schema versioning (#15) | Version from day one, validate before execution. |
| Connection lifecycle | Disconnect handling (#8), reconnection races (#16) | Explicit state machine with suspended state, buffering during negotiation. |

## Sources

- the reference proxy (Python MUD proxy): `the reference proxy source` -- direct code analysis of telnet.py (MCCP2 mid-stream switching, leftover buffer handling), gmcp.py (parse error handling), plugins/__init__.py (hot reload complexity, GC referrer walking), signals.py (undefined event ordering), buffer.py (line splitting, incomplete text units)
- the reference BT engine (Rust combat engine): `the reference BT engine source` -- direct code analysis of timeline/types.rs (branch/strikeout state pruning, uncertain state management), bt/ (behavior tree architecture), gmcp_functions.rs (GMCP field parsing with Option chaining)
- Scuffle/the reference proxy combat plugin: `the reference proxy sourceplugins/scuffle/` -- probability.py (state space management, coalescing), machinery.py (TargetInternals state complexity), bitstate.py (efficient state representation)
- the reference proxy triage plugin: `the reference proxy sourceplugins/scuffle/src/triage/` -- strategy.py (cure priority ordering), core.py (state change propagation patterns)
- RFC 854 (Telnet Protocol), RFC 1143 (Q Method for option negotiation), MCCP2 specification
- Domain expertise: telnet protocol edge cases, BEAM/OTP hot code loading semantics, ETS concurrency characteristics
