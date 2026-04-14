# Feature Landscape

**Domain:** MUD Proxy / Middleware System (Telnet Proxy with Plugin Architecture)
**Researched:** 2026-04-12
**Overall confidence:** HIGH -- based on deep analysis of the reference proxy (Python proxy, same author), the reference BT engine (Rust BT engine, same author), another project (Lua/Mudlet monolith), plus training data knowledge of TinTin++, Mudlet, MUSH clients, and IRE-family MUD ecosystems.

---

## Table Stakes

Features users expect from a MUD proxy. Missing any of these means the system is not viable as a daily driver.

| Feature | Why Expected | Complexity | Notes |
|---------|--------------|------------|-------|
| **Telnet proxying (bidirectional)** | Core function. Proxy sits between client and server, forwarding data both ways. Without this, there is no proxy. | Medium | the reference proxy implements this as `the reference proxyClient` (game-facing) + `the reference proxyServer` (user-facing) with `Receiver` pattern for multi-client fan-out. Must handle partial reads, leftover bytes, connection lifecycle. Eclipse's Elixir/OTP model maps cleanly to this with GenServer per connection side. |
| **MCCP2 decompression** | Most modern MUDs (all IRE games, many others) negotiate MCCP2 compression. Without decompression, the proxy receives garbled binary. Non-negotiable for IRE games. | Medium | the reference proxy handles this inline in `TelnetClient.data_received()` with zlib decompression toggled mid-stream when SB MCCP2 SE is received. Tricky part: compression starts *after* the SE byte, so remaining bytes in the same packet must be decompressed. the reference proxy handles this with recursive `data_received()` call. |
| **GMCP parsing and forwarding** | GMCP (Generic MUD Communication Protocol) is how modern MUDs send structured data -- character stats, room info, items, player lists. Without GMCP, the proxy is blind to game state. | Medium | the reference proxy parses raw GMCP as `header body` where body is JSON. Eclipse needs: parse GMCP subnegotiations from server, expose typed events to plugins, forward GMCP to client, and allow plugins to send GMCP to both server and client. |
| **Telnet option negotiation** | WILL/WONT/DO/DONT handshake for enabling protocol features (GMCP, MCCP2, EOR, NAWS, TTYPE). Must negotiate with server *and* present appropriate capabilities to client. | Medium | the reference proxy negotiates GMCP, EOR, MCCP2 on the server side and GMCP on the client side. Server-side: sends DO for supported options on connect. Client-side: sends WILL GMCP. Must also handle TTYPE negotiation (the reference proxy responds with "XTERM-256color"). |
| **Line splitting and prompt detection** | MUD output arrives as raw byte streams. Must split on newlines and detect prompts (usually via IAC GA or IAC EOR, not newlines). Prompt is the trigger for the evaluation loop. | Medium | the reference proxy splits on `\r\n` in `Buffer.__init__()` and detects prompts via EOR/GA telnet commands in `TelnetClient.data_received()`. Prompt detection fires `handle_data_units()` which processes the complete buffer. Critical: a "buffer" is everything between two prompts, not a single line. |
| **Dual-direction processing pipelines** | Separate pipelines for server-to-client (triggers, output modification) and client-to-server (aliases, command interception). Different concerns, different processing models. | Medium | the reference proxy has this implicitly: `handle_game_data()` processes through triggers, `handle_user_data()` processes through aliases. Eclipse should make this explicit with named pipelines and plugin subscription declarations. |
| **Pattern matching / trigger engine** | Regex triggers that fire on matching game output. The fundamental mechanism for extracting meaning from text-based MUD output. | High | the reference proxy implements four pattern types: `ExactPattern`, `StartsWithPattern`, `SubstringPattern`, `RegexPattern`. Uses the `regex` library (not `re`) for named groups, captures. Eclipse should support at least exact, starts-with, and regex patterns. The `regex` library supports recursive patterns which the reference proxy uses for named substitutions like `(?&target)`. |
| **Alias system** | Client-side command expansion. User types short command, proxy expands and/or replaces before sending to server. | Medium | the reference proxy implements `AliasNode` as a matchable that fires on client input. Same pattern/callback model as triggers but operates on the client-to-server pipeline. Critical feature for usability -- every MUD player expects aliases. |
| **Signal / event / PubSub system** | Decoupled event bus for plugins to communicate without direct dependencies. GMCP messages, state changes, plugin events all flow through this. | Medium | the reference proxy uses Blinker-based signals with named signals (`game.connect`, `game.gmcp.data`, `aetolia.afflictions.add`, etc.) and filtered receivers. Supports sender filtering and arbitrary keyword filtering. Eclipse should use OTP's built-in PubSub or Registry for this -- natural fit. |
| **Plugin framework with isolation** | Plugins as independently loadable/unloadable units with their own namespaces, config, matchables, and lifecycle. Crash in one plugin must not kill others. | High | the reference proxy's `Plugin` class gives each plugin its own `matchables` group, `signals` wrapper, and `config`. Plugin discovery via entry points and directory scanning. Eclipse's OTP supervision trees provide *better* isolation than the reference proxy's Python approach -- each plugin as a supervised process that can crash and restart independently. This is a major architectural advantage. |
| **Configuration / profiles** | Per-character or per-game settings. Proxy needs to know which server to connect to, which plugins to load, and plugin-specific settings. | Low | the reference proxy uses YAML profiles (`profile.yaml`) with server host/port, proxy port, plugin autoload list, and per-plugin config via `plugin.yaml` with defaults. Eclipse should support similar profile hierarchy. |
| **Proxy command layer** | Intercept special commands from the client that should not be forwarded to the server (e.g., `setmount horse`, `triage debug`). Distinct from aliases -- these are proxy-internal commands. | Low | the reference proxy implements this through aliases that call proxy functions instead of sending to server. The `echo()` function sends output only to the client. Eclipse should have a clear prefix or convention for proxy commands (the reference proxy uses no prefix -- aliases just match and optionally suppress server send). |
| **ANSI color handling** | Parse, strip, and manipulate ANSI escape sequences. Triggers need to match on stripped text; output may need re-colorization. | Low | the reference proxy has `ansi.py` with `strip()` for trigger matching and color utilities. `Line` class stores both `raw` (with ANSI) and stripped text. Pattern matching operates on stripped text by default, with `raw=True` option for matching against raw ANSI output. |

---

## Differentiators

Features that set Eclipse apart from existing approaches. Not expected by default, but provide significant value when present.

| Feature | Value Proposition | Complexity | Notes |
|---------|-------------------|------------|-------|
| **Hot code reloading without connection drop** | Reload plugin code while connected to the game. No disconnect, no re-login, no lost state. This is Eclipse's killer feature enabled by Elixir/OTP. | High | the reference proxy implements hot reload via `Plugin.reload()` -- unloads old modules, recreates matchables/signals, reimports, and uses `gc.get_referrers()` to replace old object references. It works but is fragile (Python's module system fights this). Elixir's hot code loading is a first-class language feature. OTP's code server handles two versions simultaneously. This should be dramatically more reliable than the reference proxy's approach. |
| **OTP-supervised plugin processes** | Each plugin runs as its own OTP process with supervision. A crashing plugin is automatically restarted without affecting the proxy or other plugins. | High | This is the architectural advantage over every other MUD proxy/client system. TinTin++ scripts crash the entire client. Mudlet Lua errors halt script execution. the reference proxy's Python plugins share a process -- an unhandled exception in a trigger can break the event loop. Eclipse's per-process model means a segfault-equivalent in a combat plugin just restarts that plugin. |
| **Behavior tree combat DSL** | Declarative, JSON-based behavior trees for combat automation. Hot-reloadable, shareable, versionable. Three-layer priority: runtime overrides > Elixir DSL > JSON defaults. | Very High | the reference BT engine validates this approach with its full BT engine: Selector/Sequence/Inverter/Succeeder/Failer/SubTree control nodes, extensive predicates (affliction checks, limb damage, lock detection, balance tracking), and per-class action nodes. the reference BT engine's BTs are pure JSON that reference subtrees, enabling composition. Eclipse should implement this as a plugin, not core, but the core needs to support the evaluation model (prompt-driven tick, timer-based transitions). |
| **Probabilistic state tracking (belief system)** | Track opponent state under imperfect information using probability/confidence rather than binary flags. Handle illusions, hidden afflictions, and deduction. | Very High | the reference proxy's `battle` plugin uses `BitState` (integer flags for fast set operations on afflictions/defenses) with the `scuffle` plugin layering probability on top. the reference BT engine's `AgentState` tracks afflictions, balances, and limb damage with branching timelines for state simulation. Eclipse's tracker plugin should combine these: fast bitfield state representation with confidence scores per-affliction, cure tracking for deduction, and illusion detection heuristics. |
| **Command queuing with action tracking** | Sophisticated queue system that wraps game queues (balance, equilibrium, etc.) with echo-based action tagging, result capture, and completion callbacks. | High | the reference proxy's `queueing.py` is the most complex single feature -- 1100+ lines. It wraps the game's native queue system with: UID-tagged commands via echo markers, multi-queue support (eqbal, bal, eq, tree, focus, pill, pipe, poultice, elixir, axes, immediate, free), batch splitting for commands exceeding queue limits, per-action callbacks, capture of output between queue markers, and throttle handling. Eclipse needs this for reliable combat automation. |
| **Log replay / divergence detection** | Record combat sessions, replay them through the route engine, compare what the BT *would have done* vs what was *actually done*. Find where and why decisions diverged. | High | the reference BT engine's core feature. `Divergence` struct records: timestamp, observed skills/venoms, per-branch planned actions, player/opponent state at divergence point, match count before divergence. This enables iterative improvement of combat routes without live testing. Eclipse should implement this as a plugin that stores timestamped logs and a separate analysis tool. |
| **Timer system (not just prompt-driven)** | Time-based triggers and delayed actions independent of the game's prompt cycle. Needed for: balance tracking, cooldown prediction, timed state transitions, delayed effects. | Medium | the reference proxy has a `delay()` function for scheduling future callbacks. Triage uses it for things like `delay(3, reset_heelrush)`. Eclipse should implement timers as first-class OTP features -- `Process.send_after/3` and `:timer` module provide this natively. More reliable than the reference proxy's approach since each timer can be a message to a supervised process. |
| **Multi-line trigger chains (then/then_maybe)** | Match a sequence of lines, optionally with gap lines, building up context across the chain. Essential for parsing multi-line game output (inventories, room descriptions, skill output). | High | the reference proxy's `Then` and `ThenMaybe` decorators enable chained triggers: first trigger enables child trigger, child adds to context, chain completes on final match or prompt. `ThenMaybe` makes intermediate steps optional. Context accumulates across all matched frames via `MatchContext`. This is one of the reference proxy's most elegant features. |
| **Named pattern substitutions** | Define reusable regex fragments like `(?&target)` that expand to `(?P<target>[A-Z][a-z']+)` across all triggers. Reduces regex duplication and errors. | Low | the reference proxy's triage plugin defines substitutions for common patterns: `target`, `caster`, `herb`, `limb`, pronoun groups (`he/she/it/they` variants). Applied via `matchables.substitute()` and expanded in `Pattern` creation. Low effort, high payoff. |
| **Plugin dependency declarations** | Plugins declare dependencies on other plugins with version constraints. Load order determined by dependency graph. | Low | the reference proxy's `plugin.yaml` has `requires.plugins` field (e.g., `aetolia >= 0.0.1`). Eclipse should enforce these at load time and build a dependency-ordered load sequence. |
| **Shared state between plugins (ETS)** | Fast concurrent reads for cross-plugin state without message passing bottlenecks. Triage reads mapper's room data; combat reads triage's affliction state. | Medium | the reference proxy uses Python module-level state (e.g., `from refproxy.plugins.aetolia import char, room`) which works in a single-process model but is fragile. Eclipse's ETS tables provide lock-free concurrent reads from any process. Much better for the multi-process plugin model. Named tables per state domain (character, room, combat) with plugins reading freely and a single owning process for writes. |
| **File-watching for live development** | Watch plugin source files for changes and auto-reload. Developer saves file, plugin reloads automatically. | Low | the reference proxy uses `watchdog` library to monitor plugin directories and config files. `on_plugin_file_event()` triggers reload with 0.5s debounce. Also watches config directory for YAML changes and rebuilds plugin config without full reload. Eclipse should use `:fs` (file system watcher) or `FileSystem` library in Elixir. |
| **Highlighter / text transformation pipeline** | Modify output before sending to client -- colorize names, highlight keywords, annotate lines with metadata. | Medium | the reference proxy's `highlighter` plugin processes lines post-match, extracting ANSI state and applying per-name colorization via registered highlighter functions. Operates on `line.output` (the mutable output form) while triggers match on stripped text. Eclipse's pipeline model (plugins modify and pass through) naturally supports this. |
| **Backdoor / remote debug access** | SSH into the running proxy for live debugging, state inspection, and REPL access. | Low | the reference proxy's profile config has a `backdoor` section with SSH settings (host, port, username, password, host keys). Eclipse should use Elixir's built-in remote shell (`--remsh`) or IEx.pry for this -- again, a natural OTP advantage that requires zero custom code. |

---

## Anti-Features

Features to explicitly NOT build. These are traps that waste effort or create architectural problems.

| Anti-Feature | Why Avoid | What to Do Instead |
|--------------|-----------|-------------------|
| **Client-side UI implementation** | The proxy is not a MUD client. Building UI (map display, health bars, button panels) in the proxy creates a monolithic system and couples proxy to a specific rendering target. | Expose structured data via GMCP/transport protocol. Let Mudlet (or any client) handle rendering. Define a clean proxy-to-client protocol, not a UI toolkit. |
| **Built-in web dashboard** | Web UI for proxy admin/monitoring adds enormous complexity (HTTP server, websockets, frontend framework, authentication) for marginal value during actual gameplay. | Use IEx remote shell for admin. Add web UI only after core proxy is battle-tested, if ever. Monitoring via log output and proxy commands. |
| **Multi-server connections per instance** | One proxy instance connecting to multiple MUD servers simultaneously adds connection management complexity, state isolation concerns, and unclear plugin scoping. | One instance = one server connection. Run multiple proxy instances for multiple games. This is the Unix philosophy and matches how players actually use proxies. |
| **Game-specific logic in core** | Embedding Aetolia-specific (or any game-specific) knowledge in the proxy core makes it impossible to reuse for other MUDs and creates maintenance debt when game mechanics change. | All game knowledge lives in plugins. Core provides: telnet, GMCP, pipelines, matchables, events, plugin lifecycle. Game plugins provide: affliction databases, combat logic, room tracking. |
| **MSDP protocol support** | MSDP (MUD Server Data Protocol) is rarely used alongside GMCP. IRE games use GMCP exclusively. Supporting MSDP adds telnet negotiation complexity for near-zero benefit in the target ecosystem. | Support GMCP only in v1. MSDP can be added later as a plugin if needed for non-IRE games. |
| **MXP protocol support** | MXP (MUD eXtension Protocol) is deprecated/abandoned by most MUD clients and servers. It was an HTML-like extension to MUD output that never gained traction. | Do not implement. If a MUD sends MXP, pass it through to the client for the client to handle (or ignore). |
| **ATCP protocol support** | ATCP (Achaea Telnet Client Protocol) is IRE's predecessor to GMCP. Modern IRE games all support GMCP. ATCP is legacy. | Do not implement. GMCP covers all ATCP functionality. If connecting to a very old server that only speaks ATCP, add as a plugin later. |
| **MSSP support in proxy** | MSSP (MUD Server Status Protocol) is for MUD listing sites to query server metadata (player count, uptime). A proxy connecting as a player has no use for MSSP. | Ignore entirely. This is a server-to-crawler protocol, not player-relevant. |
| **Built-in scripting language / custom DSL for triggers** | Creating a new scripting language for trigger/alias definition adds parser complexity, learning curve, and limits expressiveness compared to the host language. | Triggers and aliases are defined in Elixir (the host language). Plugin code IS the scripting language. For data-driven definitions, use JSON/TOML behavior trees (a la the reference BT engine) for combat routes and YAML for configuration. Do not invent a new language. |
| **Full combat system in core** | Combat automation (affliction tracking, cure prediction, offense routes) is the most complex and game-specific feature. Building it into core prevents independent iteration and game-agnostic reuse. | Combat is a *constellation* of plugins: base game data, triage (self-curing), tracker (opponent state), combat (route engine). Each independently loadable, testable, and reloadable. |
| **Synchronous pipeline processing** | Processing every line through every plugin synchronously on the hot path adds latency. With 19+ plugins, this becomes measurable. | Use async message passing for non-blocking operations. Pipeline processing should be synchronous only for the critical path (trigger matching, line modification). State updates, logging, and side effects should be async. ETS reads are already non-blocking. |

---

## Feature Dependencies

```
Telnet Proxying
  -> MCCP2 Decompression (requires telnet byte-level access)
  -> Telnet Option Negotiation (requires telnet protocol handling)
  -> GMCP Parsing (requires telnet subnegotiation)
  -> Line Splitting / Prompt Detection (requires telnet EOR/GA handling)

Line Splitting / Prompt Detection
  -> Pattern Matching / Triggers (operates on split lines)
  -> Alias System (operates on client input lines)
  -> Signal / Event System (prompt signal drives evaluation)

Plugin Framework
  -> Plugin Isolation (OTP supervision)
  -> Plugin Dependencies (load ordering)
  -> Plugin Configuration (per-plugin config)
  -> Hot Code Reloading (plugin lifecycle)
  -> File Watching (development workflow)
  -> Shared State / ETS (cross-plugin communication)

Pattern Matching / Triggers
  -> Multi-line Trigger Chains (then/then_maybe, extends trigger model)
  -> Named Pattern Substitutions (regex fragment reuse)
  -> Highlighter Pipeline (post-match text modification)

Signal / Event System
  -> GMCP Event Routing (GMCP messages as typed events)
  -> Timer System (time-based events in addition to data-driven)

Command Queuing
  -> Requires: Pattern Matching (to capture queue confirmations)
  -> Requires: Signal System (for queue state events)
  -> Requires: GMCP (for balance/equilibrium tracking via Char.Vitals)

Behavior Tree Combat DSL
  -> Requires: Command Queuing (to send planned actions)
  -> Requires: Probabilistic State Tracking (to evaluate predicates)
  -> Requires: Timer System (for prompt-driven evaluation + timed transitions)
  -> Requires: Signal System (for state change notifications)
  -> Requires: Shared State / ETS (to read game state from tracker)

Log Replay / Divergence Detection
  -> Requires: Behavior Tree Combat DSL (to replay decisions)
  -> Requires: Logging (to capture combat data)
  -> Requires: Probabilistic State Tracking (to reconstruct state)
```

---

## MVP Recommendation

### Phase 1: Core Proxy (Must ship first)

Prioritize in this order:

1. **Telnet proxying** -- without this, nothing works
2. **MCCP2 decompression** -- without this, IRE game output is unreadable
3. **Telnet option negotiation** -- GMCP and MCCP2 require negotiation
4. **GMCP parsing** -- structured game data is essential for all higher features
5. **Line splitting and prompt detection** -- triggers need lines, evaluation loop needs prompts
6. **ANSI handling** -- triggers need clean text
7. **Dual-direction pipelines** -- architectural foundation for all processing

### Phase 2: Plugin System + Matchables

8. **Plugin framework with OTP supervision** -- isolation model is the architectural bet
9. **Signal / event system** -- decoupled communication backbone
10. **Pattern matching / trigger engine** -- fundamental game text processing
11. **Alias system** -- user input processing
12. **Configuration / profiles** -- per-character settings
13. **Proxy command layer** -- internal commands
14. **Named pattern substitutions** -- trigger authoring quality of life

### Phase 3: Advanced Automation Foundation

15. **Timer system** -- time-based events
16. **Multi-line trigger chains** -- complex output parsing
17. **Hot code reloading** -- development workflow
18. **File watching** -- development workflow
19. **Shared state / ETS** -- cross-plugin data
20. **Plugin dependency declarations** -- load ordering

### Phase 4: Game Plugins + Combat

21. **Command queuing** -- reliable action execution
22. **Probabilistic state tracking** -- combat intelligence
23. **Behavior tree combat DSL** -- declarative combat routes
24. **Log replay / divergence detection** -- route improvement

### Defer Indefinitely

- **Web dashboard** -- not needed for a single-user local proxy
- **Multi-server connections** -- run multiple instances
- **MSDP / MXP / ATCP / MSSP** -- not needed for target ecosystem
- **Custom scripting language** -- Elixir is the scripting language

---

## Sources

- **the reference proxy** (Python proxy, same author): `the reference proxy source` -- Deep analysis of core engine, telnet handling, GMCP, matchables (triggers/aliases/signals), plugin system (loading, reloading, isolation, config, file watching), profiles, command queuing, triage, hunting, highlighter, battle/scuffle plugins. HIGH confidence -- primary reference implementation.
- **the reference BT engine** (Rust BT engine, same author): `the reference BT engine source` -- Analysis of behavior tree engine (BT_PRIMER.md, behavior.rs, divergence.rs, bt_match/), agent state tracking, class implementations, predicate system. HIGH confidence -- validates BT approach for combat DSL.
- **another project** (Lua/Mudlet, referenced in PROJECT.md): Not directly analyzed (XML format), but scope documented in PROJECT.md. MEDIUM confidence -- second-hand reference for feature breadth.
- **TinTin++**: Training data knowledge of features (triggers, aliases, tickers, variables, paths, speedwalking, tab completion, split screen, chat protocol). MEDIUM confidence -- well-established system, features are well-documented publicly.
- **Mudlet**: Training data knowledge of features (Lua scripting, trigger/alias/timer/key system, mapper, GMCP handling, MXP, MCCP, profiles, module system). MEDIUM confidence.
- **MUD protocol specifications**: Training data knowledge of GMCP (formerly ATCP2), MCCP2 (RFC-adjacent), MSDP, MSSP, MXP, telnet RFC 854/855. MEDIUM confidence -- protocols are stable and well-documented.
