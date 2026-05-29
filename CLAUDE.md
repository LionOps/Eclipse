<!-- GSD:project-start source:PROJECT.md -->
## Project

**Eclipse**

Eclipse is an Elixir-based MUD proxy system that sits between a telnet client (e.g., Mudlet) and a MUD server (e.g., Aetolia). It intercepts bidirectional communication streams, interprets game data (text lines, GMCP, telnet protocols), and acts on it through a plugin system. The core is mud-agnostic and client-agnostic; game-specific logic lives entirely in plugins.

**Core Value:** A reliable, extensible proxy with a plugin architecture that enables game automation — from simple state tracking to complex combat systems — without being limited by client-side performance or language constraints.

### Constraints

- **Tech stack**: Elixir/OTP — chosen for concurrency model, supervision trees, hot code reloading, process isolation
- **Protocol**: Telnet with GMCP, MCCP2 compression support
- **Client**: Must be client-agnostic (primary client is Mudlet, but no hard dependency)
- **Game**: Must be mud-agnostic at the core; game-specific logic in plugins only
- **Performance**: Must handle high-frequency combat data without lag — proxy adds latency on the critical path
- **Deployment**: Proxy and client run on the same machine (local proxy)
<!-- GSD:project-end -->

<!-- GSD:stack-start source:research/STACK.md -->
## Technology Stack

## Recommended Stack
### Core Framework
| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| Elixir | ~> 1.17+ | Primary language | OTP gives supervision trees, hot code reload, process isolation, and pattern matching -- all directly aligned with proxy + plugin architecture. No other language gives you all four simultaneously. | HIGH |
| OTP/BEAM | 27+ | Runtime platform | gen_tcp for sockets, :zlib for compression, GenServer/Supervisor for lifecycle, ETS for shared state, code loading for hot reload -- every hard problem has a built-in primitive. | HIGH |
| Mix | (bundled) | Build system | Standard Elixir build tool. No alternatives worth considering. | HIGH |
### Networking (Telnet Protocol Layer)
| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| `:gen_tcp` (Erlang stdlib) | (bundled) | Raw TCP sockets | Telnet is TCP with in-band signaling. No higher-level abstraction adds value here -- you need byte-level control for IAC parsing, subnegotiation, and MCCP2 mid-stream decompression. gen_tcp gives you `{:tcp, socket, data}` messages into a GenServer, which is exactly the right abstraction level. | HIGH |
| Ranch | ~> 2.1 | TCP listener/acceptor pool | For the client-facing side (accepting connections from Mudlet). Ranch is the Erlang ecosystem's standard TCP acceptor pool (used by Cowboy, Thousand Island, etc.). Handles accept loop, connection supervision, and backpressure. Do NOT hand-roll an acceptor. | HIGH |
| Custom telnet parser (hand-rolled) | -- | Telnet protocol FSM | There is no production-quality Elixir telnet library that handles MUD-specific telnet extensions (GMCP 0xC9, MCCP2 0x56, ATCP 0xC8, EOR 0xEF). This is a ~300-line state machine -- IAC escape handling, subnegotiation buffering, command dispatch. Build it as a pure-function parser module, not embedded in a GenServer. | HIGH |
### Compression (MCCP2)
| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| `:zlib` (Erlang stdlib) | (bundled) | MCCP2 decompression | MCCP2 is standard zlib/deflate compression negotiated via telnet option 0x56. Erlang's built-in :zlib module handles streaming decompression via `:zlib.inflateInit/1` and `:zlib.inflate/2`. Key detail: compression starts IMMEDIATELY after the SB MCCP2 SE sequence -- remaining bytes in the same TCP packet are already compressed. | HIGH |
### GMCP Protocol
| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| `Jason` | ~> 1.4 | JSON parsing for GMCP payloads | GMCP subnegotiations carry `"Package.Name {json_payload}"`. Jason is the standard Elixir JSON library -- fast, well-maintained, no competition worth considering. | HIGH |
| Custom GMCP module (hand-rolled) | -- | GMCP framing and dispatch | GMCP is telnet subnegotiation option 0xC9. Payload format: `"Char.Vitals {\"hp\":\"1234\"}"` -- a package name string followed by optional JSON. Parse by splitting on first space, JSON-decoding the rest. Trivial (~20 lines). Emit as structured events into PubSub. | HIGH |
### State Management
| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| ETS (Erlang stdlib) | (bundled) | Shared plugin state | ETS tables give lock-free concurrent reads from any process. Perfect for "triage reads mapper's room data" pattern. Use named tables with `:read_concurrency` option. One table per state domain (rooms, characters, afflictions). Plugins write via owning GenServer, read directly from ETS. | HIGH |
| GenServer | (bundled) | Plugin processes, connection lifecycle | Each plugin runs as a supervised GenServer. Plugin crashes restart cleanly via Supervisor. GenServer serializes writes to plugin-owned state. | HIGH |
| Agent | (bundled) | Simple state holders | For configuration state and small shared values that don't need GenServer's full callback set. | HIGH |
### Event System (PubSub)
| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| `Registry` (Elixir stdlib) | (bundled) | PubSub dispatch | Elixir's built-in Registry with `:duplicate` keys acts as a lightweight PubSub. Plugins register interest in event types (GMCP messages, line events, state changes). Dispatch via `Registry.dispatch/3`. No external dependency needed. | HIGH |
| `Phoenix.PubSub` | ~> 2.1 | PubSub (alternative) | If Registry's API feels limiting, Phoenix.PubSub provides topic-based pub/sub with wildcard subscriptions. But it adds a dependency for something Registry handles fine. Use only if you need distributed PubSub later. | MEDIUM |
### Plugin System
| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| OTP Supervisor | (bundled) | Plugin lifecycle management | DynamicSupervisor starts/stops plugin GenServers. `:one_for_one` strategy -- plugin crash doesn't cascade. This is the core architectural primitive. | HIGH |
| Behaviour (Elixir callbacks) | (bundled) | Plugin interface contract | Define `Eclipse.Plugin` behaviour with callbacks: `init/1`, `handle_server_line/2`, `handle_client_command/2`, `handle_gmcp/3`, `handle_event/2`. Compile-time checking of plugin implementations. | HIGH |
| `Code.compile_file/1` | (bundled) | Hot plugin loading | Load plugin modules from filesystem at runtime. Elixir's code server handles module replacement atomically. Combined with DynamicSupervisor, you can reload a plugin without dropping the telnet connection. | HIGH |
### Hot Code Reloading
| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| `:code` module (Erlang stdlib) | (bundled) | Module loading/purging | `:code.load_binary/3`, `:code.purge/1`, `:code.soft_purge/1`. BEAM supports two versions of a module simultaneously (current + old). Callers on old code finish their current call, then use new code. | HIGH |
| `FileSystem` | ~> 1.0 | File watcher for auto-reload | Watches plugin directories for changes, triggers recompile + reload. Uses OS-level filesystem events (inotify on Linux). | HIGH |
| `Code.compile_file/1` | (bundled) | Compile .ex files at runtime | Compiles a single Elixir source file and loads the resulting modules. Perfect for plugin development workflow -- save file, auto-reload. | HIGH |
### Pattern Matching Engine (Triggers)
| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| `Regex` (Elixir stdlib) | (bundled) | Regex trigger matching | Elixir's built-in Regex (backed by Erlang's `:re` which uses PCRE) handles trigger patterns. Pre-compile patterns at plugin load time via `Regex.compile!/2`. | HIGH |
| Custom matcher module | -- | Trigger/alias dispatch | Implement a matchable system: exact match, starts-with, substring, and regex patterns. Triggers run per-line on server-to-client data. Aliases run on client-to-server data. Support priority ordering, gag/edit/inject operations, enable/disable toggling. | HIGH |
### Behavior Tree Engine
| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| Custom BT engine (hand-rolled) | -- | Combat route execution | Build a custom BT engine. Core node types: Selector (try-until-success), Sequence (all-must-succeed), Inverter, Succeeder, Failer, SubTree. Trees are stateless between ticks. All persistent state lives in a controller struct. JSON-serializable tree definitions loaded from files. | HIGH |
| `Jason` | ~> 1.4 | BT definition loading | Load JSON behavior tree definitions from files. Same library as GMCP parsing. | HIGH |
### Combat/Automation DSL
| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| Elixir macros | (bundled) | DSL for complex combat logic | Elixir's macro system enables domain-specific languages that compile to efficient BEAM code. Use for the Elixir DSL layer (layer 2 of the three-layer combat route architecture). Macros define predicates, actions, and route structures that compile into modules implementing the BT node behaviour. | HIGH |
| JSON/TOML behavior trees | -- | Data-driven route definitions | Layer 3 (data-driven defaults). JSON trees loaded at runtime, hot-reloadable without recompilation. Use Jason for JSON, `toml` hex package for TOML if preferred. | HIGH |
### Configuration and Profiles
| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| TOML | ~> 0.7 (or `toml_elixir`) | Configuration files | TOML is more human-friendly than JSON, less ambiguous than YAML. Good for per-character profiles, plugin config, server settings. TOML is a better choice for Elixir because it has clearer type semantics. | MEDIUM |
| `Config` (Elixir stdlib) | (bundled) | Application config | For core proxy settings (listen port, log level). Standard `config/config.exs` pattern. | HIGH |
### Logging
| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| `Logger` (Elixir stdlib) | (bundled) | Application logging | Built-in, structured, configurable per-module. No reason to use anything else for application logs. | HIGH |
| Custom log capture | -- | MUD session logging | Separate from application logging. Capture raw server/client data streams for replay. Write to files with timestamps. This is domain-specific -- no library covers it. | HIGH |
### Testing
| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| ExUnit | (bundled) | Test framework | Standard Elixir testing. No alternatives needed. | HIGH |
| `Mox` | ~> 1.1 | Behaviour-based mocks | Mock the TCP connection, file system, and external dependencies. Mox enforces that mocks implement the same behaviour as the real module -- prevents mock drift. | HIGH |
| `StreamData` | ~> 1.1 | Property-based testing | For telnet parser, GMCP parser, and BT engine -- generate random byte sequences and verify parser invariants. Especially valuable for the telnet FSM where edge cases (IAC IAC escaping, mid-packet compression start) are subtle. | MEDIUM |
### Supporting Libraries
| Library | Version | Purpose | When to Use | Confidence |
|---------|---------|---------|-------------|------------|
| `Jason` | ~> 1.4 | JSON encoding/decoding | GMCP payloads, BT definitions, any JSON serialization | HIGH |
| `FileSystem` | ~> 1.0 | OS filesystem events | Plugin hot-reload file watching | HIGH |
| Ranch | ~> 2.1 | TCP acceptor pool | Client-side listener (Mudlet connects here) | HIGH |
| `Mox` | ~> 1.1 | Test mocking | Unit testing plugin interactions | HIGH |
| `toml` or `toml_elixir` | ~> 0.7 | TOML parsing | Profile/plugin configuration files | MEDIUM |
| `StreamData` | ~> 1.1 | Property testing | Telnet parser, GMCP parser edge cases | MEDIUM |
## Alternatives Considered
| Category | Recommended | Alternative | Why Not |
|----------|-------------|-------------|---------|
| TCP server | Ranch | Thousand Island | Ranch is more proven for raw TCP; TI optimizes for HTTP. Either works, but Ranch has more community knowledge for non-HTTP protocols. |
| TCP server | Ranch | Hand-rolled accept loop | Ranch handles supervision, connection limits, and backpressure correctly. Not worth reimplementing. |
| PubSub | Registry | Phoenix.PubSub | Extra dependency for features (distributed pub/sub) not needed by a local single-node proxy. |
| PubSub | Registry | GenEvent | Deprecated since Elixir 1.14. Do not use. |
| Config format | TOML | YAML | YAML parsing ambiguities. TOML is safer for user-edited files. |
| Config format | TOML | JSON | JSON lacks comments. Config files need comments. |
| Shared state | ETS | Mnesia | Mnesia adds transactions/replication overhead. ETS is faster for single-node read-heavy patterns. |
| Shared state | ETS | persistent_term | persistent_term is for truly static data. Not suitable for mutable combat state that changes every prompt. |
| JSON library | Jason | Poison | Jason is faster and is the community standard since ~2020. Poison is legacy. |
| Telnet library | Custom | telnetex (hex) | Abandoned, no MUD extensions, incomplete subnegotiation support. |
| BT engine | Custom | No Elixir alternatives exist | The BT engine is ~200-300 lines. The domain nodes are the real work. No library would save meaningful effort. |
| Hot reload | Code + FileSystem | Mix.Tasks.Recompile | Mix tasks are for development. Production hot-reload needs direct :code server interaction. |
| Pattern matching | Regex + custom | NimbleParsec | NimbleParsec is compile-time. Triggers are runtime-defined. Wrong tool. |
| File watcher | FileSystem | fs (Erlang) | FileSystem wraps fs with a nicer Elixir API. Use FileSystem. |
## What NOT to Use
| Technology | Why Not |
|------------|---------|
| Phoenix / Phoenix LiveView | This is not a web application. Phoenix adds HTTP routing, WebSocket support, templating -- none of which a telnet proxy needs. If a web dashboard is added later, it can be added as an optional dependency. |
| Nerves | Embedded systems framework. Not relevant. |
| Nx / Bumblebee | ML frameworks. Combat automation uses deterministic behavior trees, not neural networks. |
| Broadway | Data pipeline framework. Designed for high-volume message processing from external systems (SQS, Kafka). The proxy's throughput is trivially low (hundreds of lines/second, not millions). |
| GenStage | Same reasoning as Broadway. Back-pressure mechanisms for high-volume data pipelines. MUD data does not need back-pressure management. |
| Ecto | Database access layer. There is no relational database in this architecture. If persistent storage is needed later, consider SQLite via `ecto_sqlite3`, but ETS + file-based storage handles v1 needs. |
| Poison | Legacy JSON library. Use Jason. |
| HTTPoison / Finch / Req | HTTP clients. Not needed for a telnet proxy. If HTTP is needed later (e.g., fetching game API data), add Req at that point. |
## Installation
# Create new Elixir project
# Core dependencies (mix.exs)
## OTP Application Tree (Conceptual)
## Sources and Confidence Notes
- **Erlang :gen_tcp, :zlib, ETS, :code, Registry** -- Erlang/OTP stdlib. These are the most stable, well-documented parts of the platform. HIGH confidence from direct platform knowledge and official Erlang docs.
- **Ranch** -- Used by Cowboy (the most popular Erlang HTTP server). Extremely well-proven for TCP. HIGH confidence from ecosystem ubiquity.
- **Jason** -- De facto standard Elixir JSON library since 2019. HIGH confidence.
- **FileSystem** -- Standard Elixir file watcher wrapping OS-native inotify/FSEvents. HIGH confidence from widespread use in development tools.
- **TOML parser** -- MEDIUM confidence on specific package. `toml` and `toml_elixir` both exist on hex.pm; verify which is actively maintained before selecting. The recommendation for TOML over YAML is HIGH confidence.
- **Custom telnet/GMCP/BT implementations** -- HIGH confidence that custom is the right choice. The Elixir ecosystem does not have production-quality MUD-specific libraries.
- Specific current versions of hex packages (Ranch 2.1, Jason 1.4, etc.) are based on training data. Verify with `mix hex.info <package>` before adding to mix.exs.
- TOML package recommendation needs verification -- check which TOML library on hex.pm is actively maintained in 2026.
<!-- GSD:stack-end -->

<!-- GSD:conventions-start source:CONVENTIONS.md -->
## Conventions

### Naming

#### `oc_` prefix for DSL surface area

`oc` is the bigram representation of Eclipse — visually `o` is the sun, `c` is the crescent moon biting into it (the moment of occlusion). Semantically "oc" reads as *occlude/occult* (one body covering another).

Use `oc_` as a prefix for DSL macros/helpers that get `import`ed into user plugin modules, when the bare name would collide with `Kernel`/stdlib or read as ambiguous.

Examples: `oc_then` (vs `Kernel.then/2`), `oc_match`, `oc_send`, `oc_apply`, `oc_call`.

**Rules:**

- **Prefix with `oc_`** — DSL macros and helpers imported into user code, where the bare name would collide with `Kernel`/stdlib or read ambiguously (`then`, `match`, `send`, `apply`, `call`, etc.).
- **Don't prefix** — functions reached via a module path (e.g. `Eclipse.Plugin.start_link/1` is already namespaced).
- **Don't prefix** — internal/private helpers; they aren't surface area.

**Why:** When Eclipse DSL macros are `import`ed into plugin modules, unprefixed names silently shadow `Kernel.then/2` and friends. The `oc_` prefix:

- Moves disambiguation from every plugin author to the library.
- Signals Eclipse identity at the call site.
- Gives a unique grep token (`oc_`) for finding all DSL entry points.
<!-- GSD:conventions-end -->

<!-- GSD:architecture-start source:ARCHITECTURE.md -->
## Architecture

Architecture not yet mapped. Follow existing patterns found in the codebase.
<!-- GSD:architecture-end -->

## Invariants (load-bearing — verify before changing)

Non-obvious constraints surfaced from the code. Each "looks safe to change but isn't" —
read the reason before touching. Where an invariant can be a failing test, prefer that
form (e.g. `test/eclipse/teardown_grep_test.exs`); the notes below index the rest.

### Concurrency & process model
- The per-segment middleware/trigger chain runs **in the `Eclipse.ConnectionHandler` process** — no GenServer hop on the hot path; `conn_pid = self()` at the dispatcher call site. Adding a `GenServer.call` into this path stalls every connection.
- A chain stage that escapes `try/rescue` (e.g. `Process.exit(self(), :normal)`) must be caught by `catch kind, reason` or it kills the connection. `:gag` is a flag, never an early halt — the runner uses `Enum.reduce/3` over all stages and is gag-blind; `Segment.gagged?/1` is the only forward gate.
- A single pid can hold two monitors (owner + conn). The BEAM delivers two separate `:DOWN` messages, so the `:DOWN` handler uses two independent `if` ref-checks, not a `cond`.
- Supervision order: `PluginManager` must start **before** `TriggerDispatcher` — the dispatcher wires `PluginManager` as the ETS heir of the trigger tables in `handle_continue(:create_tables, _)`.

### ETS layout & ordering
- `register_chain` must write the chain **skeleton to ETS before the bucket marker**. Connection processes read markers without a GenServer hop; marker-first ordering opens a "skeleton == nil → chain start lost" race.
- The 3-slot `:ets.update_element/3` (step_index, ctx, idle_slot) in cursor advance is **atomic and load-bearing** for the Req. 11 race contract — do not split into two calls.
- `match_delete_with_timer_cancel/2` is the **only** supported bulk cursor-delete path; raw `:ets.match_delete` leaks armed timer refs.
- The cursor walk must skip cursors whose chain `:direction` ≠ the segment `:source` — the conn-keyed index mixes both directions; without the guard a client segment can advance/cancel a server cursor.
- The trigger bucket walk matches each row against the **original** segment, not the accumulated one — so `:gag` vs `:replace` order is unobservable ("any `:gag` wins").

### Timers & cancellation
- Chain timers are sent to the registered **name** `Eclipse.Middleware.TriggerDispatcher` (atom destination), not a pid — so ghost timers after a dispatcher restart are silently dropped. Do not "fix" this by switching to a pid.
- Only `:cancel_on`, `:absolute_timeout`, `:idle_timeout` emit `{:chain_cancelled, ...}` (SPEC Req. 9). The other five cursor-delete paths (natural completion, conn/owner `:DOWN`, unregister sweep, prompt-flush) are intentionally silent.

### Trigger registration semantics
- Imperative `register/1` triggers and all lifecycle state (`enabled`, `original_effect`) are **lost on dispatcher restart**; only declarative `oc_match` chains re-register (via each plugin's `eclipse_init/1`). Plugins needing durability must re-apply imperatively in `eclipse_init/1`.
- Imperative callers must keep `{owner, id}` unique across **both** `register/1` and `register_chain/1` — the namespaces are not mutually exclusive, and `unregister/2` returns whichever it finds first, orphaning the other.

### Security / trust boundaries
- `String.to_atom/1` on regex named-capture keys is safe **only** because capture names come from trusted compile-time plugin source. Building regexes from MUD / GMCP / config input risks unbounded atom-table growth (VM crash).
- Config (TOML) string keys are atomized only via `String.to_existing_atom/1` guarded by the plugin's schema allow-list — never `String.to_atom/1` on user input.
- Client-direction GMCP parsing applies a `source: :client` override **unconditionally** — there is no path for a client-direction GMCP segment to enter the server-direction chain.

### Telnet / wire protocol
- MCCP2 zlib state must live inside the IAC FSM: bytes remaining in the same TCP packet after `SB MCCP2 SE` are already compressed, so compression activation can't be separated from parser state.
- RFC 855 §3: literal `0xFF` (IAC) bytes inside any subneg payload must be escaped (doubled) before the wire. `escape_iac/1` runs per GMCP/subneg encode on the hot path — keep it BIF-backed, not recursive.

### Macro / compile-time (`Eclipse.Plugin`)
- The injected `require Logger` must be the **first** statement after `__eclipse_register_chains__/0` in the `__before_compile__` quote — the appended cancel/conditional clauses call `Logger.warning/1` in every plugin module.
- Emitted cancellation `handle_info` heads bind `state` via `var!(state)`; the `_ = var!(state)` suppression must run unconditionally (the wrap site is outside the author's control). Author-defined `handle_info`/`handle_call` clauses are appended in source order so they match **ahead** of framework defaults.
- ConnectionHandler chain-cache init registers on `:middleware_chain_changed` **first**, then self-sends a refresh, then reads the cached chain — race-free against rebuilds.

<!-- GSD:workflow-start source:GSD defaults -->
## GSD Workflow Enforcement

Before using Edit, Write, or other file-changing tools, start work through a GSD command so planning artifacts and execution context stay in sync.

Use these entry points:
- `/gsd:quick` for small fixes, doc updates, and ad-hoc tasks
- `/gsd:debug` for investigation and bug fixing
- `/gsd:execute-phase` for planned phase work

Do not make direct repo edits outside a GSD workflow unless the user explicitly asks to bypass it.
<!-- GSD:workflow-end -->



<!-- GSD:profile-start -->
## Developer Profile

> Profile not yet configured. Run `/gsd:profile-user` to generate your developer profile.
> This section is managed by `generate-claude-profile` -- do not edit manually.
<!-- GSD:profile-end -->
