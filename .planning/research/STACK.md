# Technology Stack

**Project:** Eclipse (Elixir MUD Proxy)
**Researched:** 2026-04-12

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

**Why not `thousand_island`:** Ranch is more battle-tested for raw TCP (Thousand Island is newer, optimized for HTTP). For a proxy accepting 1-5 client connections, Ranch's maturity matters more than throughput. However, Thousand Island (the engine behind Bandit) is also viable -- check if its API better suits GenServer-based handlers.

**Why not any hex.pm telnet library:** The few telnet packages on hex.pm (like `telnetex`) are either abandoned, don't support MUD extensions, or wrap gen_tcp unnecessarily. The protocol is simple enough that a custom implementation is both better and smaller.

### Compression (MCCP2)

| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| `:zlib` (Erlang stdlib) | (bundled) | MCCP2 decompression | MCCP2 is standard zlib/deflate compression negotiated via telnet option 0x56. Erlang's built-in :zlib module handles streaming decompression via `:zlib.inflateInit/1` and `:zlib.inflate/2`. Key detail: compression starts IMMEDIATELY after the SB MCCP2 SE sequence -- remaining bytes in the same TCP packet are already compressed. | HIGH |

**Critical implementation detail:** When MCCP2 is negotiated, the boundary between uncompressed and compressed data occurs mid-packet. The telnet parser must detect the MCCP2 subnegotiation, then feed remaining bytes from that same `dataReceived` call into the zlib decompressor. This is the most subtle bug source in MUD proxy telnet implementations.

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

**Why not Mnesia:** Overkill. Mnesia adds distributed database semantics (transactions, replication) that a single-node local proxy doesn't need. ETS is faster and simpler for the read-heavy, single-writer patterns here.

**Why not persistent_term:** Good for truly static config (game data tables), but not for mutable state. Use it for loaded game knowledge databases (affliction tables, room data), not for live combat state.

### Event System (PubSub)

| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| `Registry` (Elixir stdlib) | (bundled) | PubSub dispatch | Elixir's built-in Registry with `:duplicate` keys acts as a lightweight PubSub. Plugins register interest in event types (GMCP messages, line events, state changes). Dispatch via `Registry.dispatch/3`. No external dependency needed. | HIGH |
| `Phoenix.PubSub` | ~> 2.1 | PubSub (alternative) | If Registry's API feels limiting, Phoenix.PubSub provides topic-based pub/sub with wildcard subscriptions. But it adds a dependency for something Registry handles fine. Use only if you need distributed PubSub later. | MEDIUM |

**Recommendation:** Start with `Registry`. the reference proxy uses Blinker (Python PubSub). The Elixir equivalent is `Registry` with `:duplicate` mode -- same concept, built into the language. Migrate to Phoenix.PubSub only if you need topic wildcards or node distribution.

### Plugin System

| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| OTP Supervisor | (bundled) | Plugin lifecycle management | DynamicSupervisor starts/stops plugin GenServers. `:one_for_one` strategy -- plugin crash doesn't cascade. This is the core architectural primitive. | HIGH |
| Behaviour (Elixir callbacks) | (bundled) | Plugin interface contract | Define `Eclipse.Plugin` behaviour with callbacks: `init/1`, `handle_server_line/2`, `handle_client_command/2`, `handle_gmcp/3`, `handle_event/2`. Compile-time checking of plugin implementations. | HIGH |
| `Code.compile_file/1` | (bundled) | Hot plugin loading | Load plugin modules from filesystem at runtime. Elixir's code server handles module replacement atomically. Combined with DynamicSupervisor, you can reload a plugin without dropping the telnet connection. | HIGH |

**Why not Erlang's release handler:** Too heavyweight. Release handlers are designed for deploying entire OTP releases. For reloading individual plugin modules during a live session, direct `Code.compile_file/1` + module purge + process restart is simpler and matches the use case exactly.

### Hot Code Reloading

| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| `:code` module (Erlang stdlib) | (bundled) | Module loading/purging | `:code.load_binary/3`, `:code.purge/1`, `:code.soft_purge/1`. BEAM supports two versions of a module simultaneously (current + old). Callers on old code finish their current call, then use new code. | HIGH |
| `FileSystem` | ~> 1.0 | File watcher for auto-reload | Watches plugin directories for changes, triggers recompile + reload. Uses OS-level filesystem events (inotify on Linux). | HIGH |
| `Code.compile_file/1` | (bundled) | Compile .ex files at runtime | Compiles a single Elixir source file and loads the resulting modules. Perfect for plugin development workflow -- save file, auto-reload. | HIGH |

**Hot reload flow:**
1. FileSystem detects .ex change in plugin directory
2. `Code.compile_file/1` compiles the modified file
3. DynamicSupervisor terminates old plugin process
4. New plugin process starts with freshly loaded module
5. Plugin re-subscribes to events via Registry
6. Telnet connection is untouched throughout

### Pattern Matching Engine (Triggers)

| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| `Regex` (Elixir stdlib) | (bundled) | Regex trigger matching | Elixir's built-in Regex (backed by Erlang's `:re` which uses PCRE) handles trigger patterns. Pre-compile patterns at plugin load time via `Regex.compile!/2`. | HIGH |
| Custom matcher module | -- | Trigger/alias dispatch | Implement a matchable system: exact match, starts-with, substring, and regex patterns. Triggers run per-line on server-to-client data. Aliases run on client-to-server data. Support priority ordering, gag/edit/inject operations, enable/disable toggling. | HIGH |

**Why not NimbleParsec:** NimbleParsec builds compile-time parser combinators -- great for grammars, wrong tool for runtime regex triggers that change per-plugin. Use it only if you build a DSL that compiles trigger patterns at macro expansion time.

### Behavior Tree Engine

| Technology | Version | Purpose | Why | Confidence |
|------------|---------|---------|-----|------------|
| Custom BT engine (hand-rolled) | -- | Combat route execution | Build a custom BT engine. Core node types: Selector (try-until-success), Sequence (all-must-succeed), Inverter, Succeeder, Failer, SubTree. Trees are stateless between ticks. All persistent state lives in a controller struct. JSON-serializable tree definitions loaded from files. | HIGH |
| `Jason` | ~> 1.4 | BT definition loading | Load JSON behavior tree definitions from files. Same library as GMCP parsing. | HIGH |

**Why custom and not an off-the-shelf BT library:** No Elixir BT library exists with the right abstraction -- specifically: (1) JSON-serializable tree definitions for hot-reloading, (2) stateless ticks with external controller, (3) user-extensible node types via behaviours. the reference BT engine's `the-bt-crate` crate is ~200 lines of Rust. The Elixir port will be similar in size. The BT engine is simple; the domain-specific nodes (predicates, actions) are where the real complexity lives.

**BT architecture from the reference BT engine:**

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

**Why not YAML:** YAML has well-documented parsing ambiguity issues (the "Norway problem", boolean coercion). TOML avoids these. For a project where config files are user-edited, TOML's explicitness prevents foot-guns.

**Why not JSON for config:** JSON lacks comments. User-edited config files need comments.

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

```bash
# Create new Elixir project
mix new eclipse --sup

# Core dependencies (mix.exs)
defp deps do
  [
    # TCP acceptor pool for client connections
    {:ranch, "~> 2.1"},

    # JSON for GMCP and BT definitions
    {:jason, "~> 1.4"},

    # File watching for hot-reload
    {:file_system, "~> 1.0"},

    # Configuration files
    {:toml, "~> 0.7"},

    # Testing
    {:mox, "~> 1.1", only: :test},
    {:stream_data, "~> 1.1", only: [:test, :dev]},
  ]
end
```

## OTP Application Tree (Conceptual)

```
Eclipse.Application (Application)
  |
  +-- Eclipse.Supervisor (Supervisor, :one_for_one)
       |
       +-- Eclipse.Connection.Supervisor (Supervisor)
       |    |
       |    +-- Eclipse.Connection.Server (GenServer -- outbound to MUD)
       |    +-- Eclipse.Connection.Listener (Ranch listener -- inbound from clients)
       |
       +-- Eclipse.Pipeline.Supervisor (Supervisor)
       |    |
       |    +-- Eclipse.Pipeline.ServerToClient (GenServer -- S2C processing)
       |    +-- Eclipse.Pipeline.ClientToServer (GenServer -- C2S processing)
       |
       +-- Eclipse.Plugin.Supervisor (DynamicSupervisor)
       |    |
       |    +-- [Plugin GenServers, started dynamically]
       |
       +-- Eclipse.Event.Registry (Registry, :duplicate)
       |
       +-- Eclipse.State.Manager (GenServer -- owns ETS tables)
       |
       +-- Eclipse.Config.Server (GenServer -- profile/config management)
       |
       +-- Eclipse.Reload.Watcher (GenServer -- FileSystem events)
```

## Sources and Confidence Notes

- **Erlang :gen_tcp, :zlib, ETS, :code, Registry** -- Erlang/OTP stdlib. These are the most stable, well-documented parts of the platform. HIGH confidence from direct platform knowledge and official Erlang docs.
- **Ranch** -- Used by Cowboy (the most popular Erlang HTTP server). Extremely well-proven for TCP. HIGH confidence from ecosystem ubiquity.
- **Jason** -- De facto standard Elixir JSON library since 2019. HIGH confidence.
- **FileSystem** -- Standard Elixir file watcher wrapping OS-native inotify/FSEvents. HIGH confidence from widespread use in development tools.
- **TOML parser** -- MEDIUM confidence on specific package. `toml` and `toml_elixir` both exist on hex.pm; verify which is actively maintained before selecting. The recommendation for TOML over YAML is HIGH confidence.
- **Custom telnet/GMCP/BT implementations** -- HIGH confidence that custom is the right choice. The Elixir ecosystem does not have production-quality MUD-specific libraries.

**Unverified claims (LOW confidence):**
- Specific current versions of hex packages (Ranch 2.1, Jason 1.4, etc.) are based on training data. Verify with `mix hex.info <package>` before adding to mix.exs.
- TOML package recommendation needs verification -- check which TOML library on hex.pm is actively maintained in 2026.
