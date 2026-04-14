# Architecture Patterns

**Domain:** Elixir MUD proxy with plugin system
**Researched:** 2026-04-12

## Recommended Architecture

Eclipse is a bidirectional TCP proxy with two socket connections (client-facing server, MUD-facing client) bridged by a processing engine. The OTP supervision tree provides process isolation between core infrastructure and plugins. Data flows through two distinct pipelines (server-to-client, client-to-server), with plugins subscribing to one or both. Shared state lives in ETS for lock-free concurrent reads; coordination happens via PubSub events.

### Process Topology (Supervision Tree)

```
Eclipse.Application
|
+-- Eclipse.Supervisor (rest_for_one)
    |
    +-- Eclipse.Registry (named process registry for plugins)
    |
    +-- Eclipse.EventBus (PubSub GenServer - central event dispatcher)
    |
    +-- Eclipse.SharedState (ETS table owner process)
    |
    +-- Eclipse.TimerManager (GenServer - manages named timers)
    |
    +-- Eclipse.Connection.Supervisor (one_for_all)
    |   |
    |   +-- Eclipse.Connection.MudClient (GenServer wrapping :gen_tcp)
    |   |       Connects to MUD server, handles MCCP2 decompression,
    |   |       telnet protocol parsing, GMCP subneg extraction
    |   |
    |   +-- Eclipse.Connection.ClientServer (GenServer wrapping :gen_tcp listen)
    |   |       Accepts client (Mudlet) connections, handles client telnet,
    |   |       forwards GMCP subneg from client to MUD
    |   |
    |   +-- Eclipse.Pipeline.ServerToClient (GenServer - S2C processing chain)
    |   |       Receives parsed data units from MudClient,
    |   |       runs them through plugin pipeline, sends result to ClientServer
    |   |
    |   +-- Eclipse.Pipeline.ClientToServer (GenServer - C2S processing chain)
    |           Receives parsed input from ClientServer,
    |           runs through alias/command matching, sends result to MudClient
    |
    +-- Eclipse.Plugin.Supervisor (one_for_one - plugin crash isolation)
        |
        +-- Eclipse.Plugin.Loader (GenServer - discovers, loads, reloads plugins)
        |
        +-- Eclipse.Plugin.Worker:mapper (GenServer)
        +-- Eclipse.Plugin.Worker:aetolia (GenServer)
        +-- Eclipse.Plugin.Worker:triage (GenServer)
        +-- Eclipse.Plugin.Worker:combat (GenServer)
        +-- ... (one child per loaded plugin)
```

**Why `rest_for_one` at the top level:** The connection layer depends on the registry, event bus, and shared state being alive. If any infrastructure process dies, everything downstream restarts cleanly. But plugin crashes (under `one_for_one`) never affect connections.

**Why `one_for_all` for connections:** If the MUD connection drops, the pipelines must reset. If a pipeline dies, the connection state is inconsistent. These four processes form a single logical unit.

**Why `one_for_one` for plugins:** A crashing mapper must not kill triage. Each plugin is independently supervised and independently restartable.

### Component Boundaries

| Component | Responsibility | Communicates With |
|-----------|---------------|-------------------|
| `Eclipse.Connection.MudClient` | TCP to MUD server, MCCP2 decompress, telnet byte parsing, produces typed DataUnits | Pipeline.S2C (sends parsed units), Pipeline.C2S (receives commands to send) |
| `Eclipse.Connection.ClientServer` | TCP listener for client, accepts connections, handles client-side telnet | Pipeline.C2S (sends parsed input), Pipeline.S2C (receives processed output) |
| `Eclipse.Pipeline.ServerToClient` | Runs S2C plugin chain in priority order, supports gag/edit/inject | MudClient (input), ClientServer (output), Plugin workers (calls pipeline callbacks) |
| `Eclipse.Pipeline.ClientToServer` | Runs C2S plugin chain (alias matching, command interception) | ClientServer (input), MudClient (output), Plugin workers (calls pipeline callbacks) |
| `Eclipse.EventBus` | Typed PubSub: GMCP events, state changes, lifecycle events | All plugins subscribe, pipelines and connections publish |
| `Eclipse.SharedState` | Owns ETS tables, provides read helpers, handles writes via GenServer calls | All plugins read (direct ETS), write via GenServer call to owner |
| `Eclipse.Plugin.Loader` | Discovers plugins, compiles/loads modules, handles hot reload, manages file watchers | Plugin.Supervisor (starts/stops children), Registry (registers plugin names) |
| `Eclipse.Plugin.Worker` | Per-plugin GenServer holding plugin state, exposing pipeline callbacks and event handlers | Pipelines (called synchronously during chain), EventBus (subscriptions), SharedState (reads/writes) |
| `Eclipse.Registry` | Named process lookup via `Registry` module | All components (find processes by name) |
| `Eclipse.TimerManager` | Named timers with callbacks, supports one-shot and repeating | Plugins (create/cancel timers), EventBus (timer fire events) |

### Data Flow

#### Server-to-Client (S2C) Pipeline

```
MUD Server
    | (raw TCP bytes)
    v
MudClient GenServer
    | 1. Buffer incoming bytes
    | 2. If MCCP2 enabled: zlib decompress
    | 3. Telnet state machine: parse IAC sequences
    | 4. Extract subnegotiations (GMCP -> EventBus)
    | 5. Split on EOR/GA markers into "prompt groups"
    | 6. Within each group: split text on \n into lines
    | 7. Produce list of DataUnit structs:
    |    - {:text, line_string, line_index}
    |    - {:gmcp, header, body}
    |    - {:telnet_command, command, args}
    |    - {:prompt, prompt_string}
    v
Pipeline.ServerToClient GenServer
    | 1. Receive DataUnit list (one prompt group)
    | 2. For each DataUnit:
    |    a. Pre-match event (EventBus publish)
    |    b. Run through plugin chain in priority order:
    |       Plugin A (pri 100) -> Plugin B (pri 200) -> Plugin C (pri 300)
    |       Each plugin returns: {:pass, unit} | {:edit, new_unit} | :gag | {:inject, [new_units]}
    |    c. Post-match event (EventBus publish)
    | 3. Collect surviving/modified units
    | 4. Prompt-specific: after all lines processed, emit prompt event
    |    (plugins do evaluation/decision-making here)
    | 5. Serialize units back to telnet bytes
    v
ClientServer GenServer
    | Writes processed bytes to client socket
    v
Client (Mudlet)
```

#### Client-to-Server (C2S) Pipeline

```
Client (Mudlet)
    | (raw TCP bytes, typically CR LF delimited commands)
    v
ClientServer GenServer
    | 1. Buffer incoming bytes
    | 2. Handle client-side telnet (GMCP subneg passthrough)
    | 3. Split on CR LF into individual commands
    | 4. Check for proxy prefix (e.g., lines starting with "#")
    |    -> Proxy commands go to Pipeline.C2S as {:proxy_command, cmd, args}
    |    -> Normal input goes as {:user_input, text}
    v
Pipeline.ClientToServer GenServer
    | 1. If proxy command: dispatch to command handler, do NOT forward to MUD
    | 2. If user input: run through C2S plugin chain (alias expansion):
    |    Plugin chain can: {:pass, text} | {:replace, new_text} | :intercept | {:expand, [commands]}
    | 3. Collect output commands
    v
MudClient GenServer
    | Writes commands to MUD socket (with CR LF)
    v
MUD Server
```

#### Event Flow (Parallel to Pipelines)

```
GMCP received in MudClient
    |
    +---> Pipeline.S2C (for inline processing/gagging)
    |
    +---> EventBus.publish({:gmcp, "Char.Vitals", %{hp: 1000, ...}})
              |
              +---> Plugin:aetolia (updates char state in ETS)
              +---> Plugin:triage (reads char state, makes curing decision)
              +---> Plugin:combat (reads state, evaluates route)
```

Events and pipeline processing are NOT the same thing:
- **Pipeline callbacks** are synchronous, ordered, and can modify data. They run sequentially within a single prompt group.
- **Event subscriptions** are notifications. Plugins react but do not modify the data in-flight. Events fire after the pipeline has processed the relevant unit.

This separation prevents plugins from interfering with each other's pipeline modifications while still allowing reactive behavior.

## Patterns to Follow

### Pattern 1: DataUnit as the Pipeline Currency

Every piece of data flowing through the system is a typed struct. The pipeline never operates on raw bytes.

**What:** Define a tagged union of data types that the pipeline operates on.
**When:** Always. This is the fundamental abstraction.

```elixir
defmodule Eclipse.DataUnit do
  @type t ::
    {:text, String.t(), metadata :: map()}
    | {:gmcp, header :: String.t(), body :: term()}
    | {:telnet_command, command :: byte(), args :: binary()}
    | {:prompt, String.t(), metadata :: map()}

  @type pipeline_result ::
    {:pass, t()}
    | {:edit, t()}
    | :gag
    | {:inject, before :: [t()], after :: [t()]}
end
```

**Why:** the reference proxy's `DataUnit` pattern (TextDataUnit, GMCPUnit, TelnetCommandUnit) works well. Elixir's tagged tuples are the natural equivalent. The pipeline chain calls each plugin's callback with a DataUnit and expects a pipeline_result back. This is clean, composable, and easy to reason about.

### Pattern 2: Plugin as a Behaviour + GenServer

Each plugin is a module implementing the `Eclipse.Plugin` behaviour, run as a GenServer under the plugin supervisor.

**What:** A behaviour that declares pipeline subscriptions, event subscriptions, and lifecycle hooks.
**When:** Every plugin implements this.

```elixir
defmodule Eclipse.Plugin do
  @type priority :: non_neg_integer()

  @callback init(config :: map()) :: {:ok, state :: term()}
  @callback pipelines() :: [
    {:s2c, priority()} | {:c2s, priority()}
  ]
  @callback events() :: [String.t()]

  @callback handle_s2c(data_unit :: DataUnit.t(), state :: term()) ::
    {DataUnit.pipeline_result(), term()}
  @callback handle_c2s(input :: term(), state :: term()) ::
    {DataUnit.pipeline_result(), term()}
  @callback handle_event(event :: term(), state :: term()) ::
    {:ok, term()}

  @optional_callbacks [handle_s2c: 2, handle_c2s: 2, handle_event: 2]
end
```

**Why:** OTP behaviours are Elixir's equivalent of the reference proxy's plugin base class plus decorators. The `pipelines/0` callback replaces the reference proxy's decorator-based subscription (`@match.trigger`, `@match.hook`). Priorities are explicit integers rather than implicit decorator ordering.

### Pattern 3: Pipeline Chain via Reduce

The pipeline is a `reduce` over the sorted plugin list. Each plugin sees the (possibly modified) output of the previous one.

**What:** Pipeline execution as a functional fold.
**When:** Every time a DataUnit needs processing.

```elixir
defmodule Eclipse.Pipeline do
  def run_chain(data_unit, plugins_sorted_by_priority) do
    Enum.reduce_while(plugins_sorted_by_priority, {:pass, data_unit}, fn
      _plugin, :gag ->
        {:halt, :gag}

      plugin, {:pass, unit} ->
        result = Eclipse.Plugin.Worker.process(plugin, unit)
        {:cont, result}

      plugin, {:edit, unit} ->
        result = Eclipse.Plugin.Worker.process(plugin, unit)
        {:cont, result}

      _plugin, {:inject, _before, _after} = inject ->
        # Inject creates new units that themselves go through remaining chain
        {:cont, inject}
    end)
  end
end
```

**Why:** This matches the PROJECT.md requirement: "Plugin pipeline with priority ordering -- each plugin sees (possibly modified) output of the previous." `Enum.reduce_while` short-circuits on gag, which is efficient for lines that are gagged early in the chain.

### Pattern 4: ETS for Shared Read State, GenServer for Writes

Shared game state (character stats, room data, afflictions) lives in ETS tables owned by the SharedState process. Plugins read directly from ETS (concurrent, no bottleneck). Writes go through a GenServer call to serialize updates.

**What:** ETS as a concurrent read cache with serialized writes.
**When:** Any state that multiple plugins need to read (character data, room, afflictions, defenses).

```elixir
defmodule Eclipse.SharedState do
  use GenServer

  def read(table, key), do: :ets.lookup(table, key)
  def read_all(table), do: :ets.tab2list(table)

  # Writes serialize through the GenServer to prevent races
  def write(table, key, value) do
    GenServer.call(__MODULE__, {:write, table, key, value})
  end

  def handle_call({:write, table, key, value}, _from, state) do
    :ets.insert(table, {key, value})
    # Optionally publish change event
    Eclipse.EventBus.publish({:state_changed, table, key, value})
    {:reply, :ok, state}
  end
end
```

**Why:** This is the pattern described in PROJECT.md: "Shared state between plugins via ETS or equivalent (e.g., triage reads mapper's room data)." The read path has zero message-passing overhead. The write path serializes to prevent lost updates. In the reference proxy, inter-plugin state sharing is done via module-level globals (e.g., `from refproxy.plugins import aetolia; aetolia.char.hp`). ETS is the Elixir equivalent with better concurrency properties.

### Pattern 5: EventBus via Registry-based PubSub

Use Elixir's `Registry` module in `:duplicate` mode as a lightweight PubSub. No external dependency needed.

**What:** Topic-based PubSub using the built-in Registry.
**When:** All event-driven communication between components.

```elixir
defmodule Eclipse.EventBus do
  def subscribe(topic) do
    Registry.register(Eclipse.PubSub, topic, [])
  end

  def publish(topic, payload) do
    Registry.dispatch(Eclipse.PubSub, topic, fn entries ->
      for {pid, _} <- entries do
        send(pid, {:event, topic, payload})
      end
    end)
  end
end
```

**Why:** the reference proxy uses Blinker (Python signal library) for its event system. Elixir's Registry in duplicate mode is the direct equivalent: multiple processes can register for the same key (topic), and dispatch fans out to all. This avoids pulling in a dependency like Phoenix.PubSub for what is a single-node application.

### Pattern 6: Telnet State Machine as a Pure Module

The telnet protocol parser should be a pure functional module that takes bytes and returns `{parsed_units, remaining_bytes, new_parser_state}`. The GenServer wraps it but the parsing logic is stateless and testable.

**What:** Separate protocol parsing from process management.
**When:** MudClient and ClientServer both need telnet parsing.

```elixir
defmodule Eclipse.Telnet.Parser do
  defstruct [:state, :buffer, :compression, :zlib_context]

  @type parse_result :: {[DataUnit.t()], binary(), t()}

  @spec parse(t(), binary()) :: parse_result()
  def parse(%__MODULE__{state: :default} = parser, <<0xFF, rest::binary>>) do
    parse(%{parser | state: :command}, rest)
  end
  # ... state machine transitions
end
```

**Why:** the reference proxy's TelnetClient.data_received is a method with mutable state (self.state, self.leftover, self.compression). The Elixir version should separate the parser state machine from the process. This makes the parser independently testable with binary fixtures and enables property-based testing of the telnet state machine.

### Pattern 7: Matchable System as Module + Pattern Registry

Rather than the reference proxy's decorator-based system, Eclipse should use a declarative matchable definition that plugins register at load time.

**What:** Plugins declare their triggers and aliases as data, registered with the pipeline at load time.
**When:** Plugin initialization.

```elixir
defmodule Eclipse.Matchable do
  defstruct [:pattern, :callback, :priority, :type, :options]

  @type match_type :: :trigger | :alias | :hook
  @type t :: %__MODULE__{
    pattern: Regex.t() | String.t(),
    callback: (map() -> term()),
    priority: non_neg_integer(),
    type: match_type(),
    options: keyword()
  }
end

# In a plugin module:
defmodule Eclipse.Plugins.Aetolia do
  @behaviour Eclipse.Plugin

  def matchables() do
    [
      %Eclipse.Matchable{
        type: :trigger,
        pattern: ~r/^You have slain (?P<target>\w+)\.$/,
        callback: &handle_kill/1,
        priority: 100
      },
      %Eclipse.Matchable{
        type: :alias,
        pattern: "^tt (.+)$",
        callback: &handle_target/1,
        priority: 100
      }
    ]
  end
end
```

**Why:** the reference proxy's decorator system (`@match.trigger("pattern")`) is elegant but relies on Python's import-time side effects. In Elixir, the equivalent is returning data from a callback. This is more explicit, easier to reason about during hot reload (you can diff old and new matchable sets), and works naturally with OTP supervision.

## Anti-Patterns to Avoid

### Anti-Pattern 1: Single Pipeline GenServer Bottleneck
**What:** Making the pipeline GenServer synchronously call each plugin GenServer in sequence via `GenServer.call`.
**Why bad:** Each `GenServer.call` is a message send + receive. For 10 plugins processing 50 lines per prompt group, that is 500 round-trip messages. At combat speed (multiple prompt groups per second), this adds unacceptable latency.
**Instead:** The pipeline GenServer should execute plugin callbacks inline. Plugins register compiled callback functions (not process references) with the pipeline. The pipeline calls the functions directly within its own process context. Plugin *state* lives in ETS (for reads) or is passed through the callback. The plugin GenServer handles lifecycle, event subscriptions, and writes, but pipeline-hot-path execution avoids message passing.

### Anti-Pattern 2: Shared Mutable State via Plugin Module Attributes
**What:** Using module attributes or process dictionaries for state that other plugins read.
**Why bad:** Module attributes are compile-time constants. Process dictionaries are process-local. Neither supports cross-plugin reads.
**Instead:** ETS for shared read state, GenServer calls for writes.

### Anti-Pattern 3: Event-Driven Pipeline Modification
**What:** Having plugins subscribe to events and then retroactively modify pipeline output.
**Why bad:** Race conditions. Pipeline output has already been sent to the client by the time an event handler runs.
**Instead:** Keep pipeline (synchronous, ordered, can modify) and events (async, unordered, read-only notifications) as completely separate systems.

### Anti-Pattern 4: Monolithic Telnet Connection Process
**What:** Putting TCP socket management, telnet parsing, MCCP2 decompression, GMCP extraction, and pipeline dispatch all in one GenServer.
**Why bad:** Impossible to test parsing without a socket. Impossible to restart decompression without dropping the connection. Mixing concerns.
**Instead:** Layer them: Socket GenServer -> Telnet Parser (pure module) -> GMCP extractor (pure module) -> Pipeline dispatch. The GenServer owns the socket and calls pure functions for parsing.

### Anti-Pattern 5: Hot Reload via Code.delete/purge on Plugin Modules
**What:** Using Erlang's built-in hot code swap (`:code.purge`, `:code.delete`) directly for plugin reloading.
**Why bad:** Erlang's hot code swap allows at most two versions of a module. If a reload fails mid-swap, you lose both versions. It also does not handle process state migration automatically.
**Instead:** Supervised restart pattern: stop the plugin worker, recompile the module, start a fresh worker. The supervision tree handles the lifecycle cleanly. Plugin state that must survive reload goes into ETS (persistent across process restarts). See the Hot Reload section below.

## Hot Code Reloading Architecture

Hot reload is a core requirement: reload plugins without dropping the telnet connection. The architecture must handle three cases:

### Case 1: Plugin Code Change (Most Common)
```
1. File watcher detects .ex file change in plugin directory
2. Plugin.Loader receives notification (debounced, 500ms)
3. Plugin.Loader calls Plugin.Supervisor to terminate the plugin worker
4. Pipeline unregisters the plugin's callbacks (pipeline continues without this plugin)
5. Plugin.Loader recompiles the plugin module(s)
6. If compilation fails: log error, plugin stays unloaded, system continues
7. If compilation succeeds:
   a. Plugin.Supervisor starts new worker
   b. Worker calls init/1, registers pipeline callbacks and event subscriptions
   c. Worker reads persistent state from ETS (state survives process death)
8. EventBus publishes {:plugin_reloaded, plugin_name}
```

### Case 2: Plugin Config Change
```
1. File watcher detects .yaml/.toml config change
2. Plugin.Loader reads and validates new config
3. Plugin.Loader sends {:config_updated, new_config} to the plugin worker
4. Worker handles the message, updates its internal state
5. No process restart needed
```

### Case 3: Behavior Tree / Route File Change (Combat Plugin)
```
1. File watcher detects .json BT file change
2. Plugin.Loader sends {:bt_updated, path, new_tree} to combat plugin worker
3. Combat plugin re-parses the BT, replaces the in-memory tree
4. Current evaluation (if mid-combat) completes with old tree
5. Next evaluation uses new tree
6. No process restart needed
```

**Key Insight from the reference proxy:** the reference proxy's reload system (Plugin.reload) does this:
1. Save old matchables and signals
2. Remove old modules from sys.modules
3. Re-import (which re-executes decorators, creating new matchables)
4. If reload fails: restore old matchables/signals/modules
5. If reload succeeds: destroy old matchables/signals, replace references via gc.get_referrers

Eclipse's OTP approach is cleaner because supervision handles rollback naturally. A failed start means the supervisor's restart strategy kicks in (with max_restarts limiting restart loops). There is no need to manually track and replace object references.

**State Preservation Across Reloads:**
- **Transient state** (e.g., "currently in combat loop"): Lost on reload. Acceptable -- combat state reconstructs from next prompt.
- **Persistent state** (e.g., character afflictions, room data): Lives in ETS. Survives process restart because ETS tables are owned by SharedState, not the plugin.
- **Configuration state** (e.g., curing priorities): Lives in config files, re-read on reload.

## Plugin System Design with OTP

### Plugin Discovery and Loading

Plugins are Elixir modules in a known directory structure:

```
plugins/
  mapper/
    lib/
      mapper.ex           # implements Eclipse.Plugin behaviour
      mapper/
        pathfinding.ex
        room_tracker.ex
    config/
      mapper.toml
  aetolia/
    lib/
      aetolia.ex
      aetolia/
        gmcp.ex
        character.ex
        afflictions.ex
    config/
      aetolia.toml
    data/
      affliction_table.json
```

The Plugin.Loader scans the plugins directory, compiles each plugin's `lib/` tree into BEAM modules, and starts a worker under the Plugin.Supervisor. Plugins declare their dependencies (e.g., triage depends on aetolia) so the loader can enforce load order.

### Plugin Lifecycle

```
discovered -> compiled -> started -> running <-> reloading
                                       |
                                       v
                                    stopped
```

1. **Discovered:** Plugin directory found, metadata (config) read
2. **Compiled:** Elixir source compiled to BEAM
3. **Started:** Worker GenServer started under supervisor
4. **Running:** Plugin is processing pipeline callbacks and events
5. **Reloading:** Code change detected, going through reload cycle
6. **Stopped:** Worker terminated (manual unload or fatal error)

### Inter-Plugin Communication

Three mechanisms, used for different purposes:

1. **ETS reads** (synchronous, fast): `Eclipse.SharedState.read(:character, :hp)` -- Triage reads aetolia's character data. No coupling to the aetolia process.

2. **EventBus** (async, decoupled): Aetolia publishes `{:aetolia, :affliction_gained, %{name: :paralysis}}`. Triage subscribes to `"aetolia.affliction_gained"` and reacts. Neither knows about the other.

3. **Direct GenServer calls** (when needed): `Eclipse.Plugin.Worker.call(:combat, {:set_target, "Somebody"})` -- Only for explicit commands, not data sharing. Avoid for hot-path code.

**Rule of thumb:** Use ETS for "what is the current state?" Use EventBus for "something just happened." Use GenServer calls for "do this specific thing."

## Process Topology: Pipeline Hot-Path Optimization

The critical performance concern is the pipeline hot-path. During combat, the MUD sends multiple prompt groups per second, each containing dozens of lines. The pipeline must process these with minimal added latency.

**Architecture decision: Inline callback execution, not message passing.**

```
Pipeline.ServerToClient (GenServer)
    |
    | Holds: ordered list of {priority, callback_fn, plugin_name}
    | On each prompt group:
    |   1. For each DataUnit in group:
    |      result = Enum.reduce_while(callbacks, unit, fn {_pri, cb, _name}, acc ->
    |        case cb.(acc) do
    |          {:pass, unit} -> {:cont, unit}
    |          {:edit, unit} -> {:cont, unit}
    |          :gag -> {:halt, :gag}
    |          {:inject, before, after} -> {:cont, {:inject, before, acc, after}}
    |        end
    |      end)
    |   2. Append surviving units to output buffer
    |   3. After all units: emit prompt event, flush output to client
```

Plugins register their callback functions (closures that capture their state reference -- an ETS table key or a ref) when they start. The pipeline calls these functions directly in its own process. No message passing on the hot path.

**When a plugin reloads:** The pipeline atomically swaps the callback list. During the swap, a brief window exists where the old callbacks are still running for the current prompt group. The next prompt group uses the new callbacks. This is acceptable because prompt groups are the natural consistency boundary.

## Scalability Considerations

| Concern | At 1 user (typical) | At 5 users (alt characters) | Notes |
|---------|---------------------|----------------------------|-------|
| Connections | 1 MUD + 1 client | 5 instances of the application | Single proxy = single connection (per PROJECT.md). Multiple characters = multiple proxy instances. |
| Pipeline throughput | Dozens of lines/sec | Same per instance | Each instance is independent. No shared state between instances. |
| Plugin count | 10-15 plugins | Same | Linear pipeline cost. 15 plugins at microseconds each = negligible. |
| ETS table size | Small (character state, room data) | Same | ETS handles millions of rows. Game state is small. |
| Memory | <100MB | <100MB per instance | Elixir processes are lightweight. BEAM VM overhead is fixed. |

Scalability is not a concern for this domain. A single MUD connection produces at most a few KB/sec of data. The architecture decisions are driven by **latency** (minimize pipeline processing time) and **reliability** (plugins must not crash the proxy), not throughput.

## Suggested Build Order

Based on component dependencies, the system should be built in this order:

### Phase 1: Core Proxy (Foundation)
Build these first -- everything else depends on them:

1. **Telnet Parser** (pure module) - no dependencies, fully testable
2. **DataUnit types** - struct definitions used everywhere
3. **MudClient GenServer** - wraps parser + TCP socket
4. **ClientServer GenServer** - wraps parser + TCP listener
5. **Basic passthrough** - MudClient <-> ClientServer forwarding without pipelines

**Why first:** Until bytes flow between client and MUD, nothing else can be tested against real data. This is the foundation.

### Phase 2: Pipeline Infrastructure
Build the processing layer:

1. **EventBus** (Registry-based PubSub)
2. **SharedState** (ETS table owner)
3. **Pipeline.ServerToClient** (with callback registration, no plugins yet)
4. **Pipeline.ClientToServer** (same)
5. **Matchable system** (pattern matching engine for triggers/aliases)

**Why second:** The pipelines are where all plugin processing happens. They must work correctly before plugins exist.

### Phase 3: Plugin System
Build plugin lifecycle:

1. **Eclipse.Plugin behaviour** definition
2. **Plugin.Worker GenServer** (generic plugin wrapper)
3. **Plugin.Loader** (discovery, compilation, registration)
4. **Plugin.Supervisor** (one_for_one supervision)
5. **Hot reload** (file watcher + recompile + supervised restart)

**Why third:** Depends on pipelines (to register callbacks) and EventBus (to subscribe). Must be solid before game-specific plugins are written.

### Phase 4: GMCP and Protocol Extensions
Build protocol support on top of the foundation:

1. **GMCP parser** (extract from telnet subnegotiations)
2. **GMCP event integration** (parsed GMCP -> EventBus)
3. **MCCP2 decompression** (zlib streaming decompression in MudClient)
4. **Telnet option negotiation** (WILL/WONT/DO/DONT state machine)

**Why fourth:** GMCP is needed for game-specific plugins but not for the basic proxy or plugin system. MCCP2 is an optimization that can be added once the uncompressed path works.

### Phase 5: Game Infrastructure Plugins
Build the core plugins that other plugins depend on:

1. **Aetolia plugin** (GMCP handlers, character state, room state -> ETS)
2. **Prompt plugin** (prompt parsing, prompt-driven evaluation events)
3. **Aliases plugin** (proxy command layer, command expansion)
4. **Logger plugin** (line capture, log storage)

**Why fifth:** These provide the shared game state (ETS) and prompt-driven evaluation loop that combat/triage plugins depend on.

### Phase 6: Advanced Plugins
Build game-specific logic:

1. **Triage** (affliction tracking, curing decisions)
2. **Tracker** (enemy state with belief system)
3. **Combat** (route engine, behavior trees)
4. **Timer system** (time-based triggers)
5. **Mapper** (room tracking, pathfinding)

**Why last:** Maximum dependency on everything below. These are where game-specific complexity lives.

### Dependency Graph

```
Phase 1: Telnet Parser -> MudClient/ClientServer -> Basic Passthrough
              |
Phase 2: EventBus, SharedState -> Pipelines -> Matchable System
              |
Phase 3: Plugin Behaviour -> Worker -> Loader -> Supervisor -> Hot Reload
              |
Phase 4: GMCP Parser -> GMCP Events -> MCCP2 -> Telnet Negotiation
              |
Phase 5: Aetolia Plugin -> Prompt Plugin -> Aliases -> Logger
              |
Phase 6: Triage -> Tracker -> Combat (BT Engine) -> Timer -> Mapper
```

## Sources

- the reference proxy source code at `the reference proxy source` -- primary architectural reference for proxy design, plugin system, matchable patterns, signal/event system, telnet protocol handling, GMCP parsing, and hot reload strategy
- the reference BT engine source code at `the reference BT engine source` -- reference for behavior tree architecture, timeline/state branching, and combat evaluation patterns
- Elixir/OTP standard patterns (GenServer, Supervisor, Registry, ETS) -- from training data, HIGH confidence as these are core language features
- Confidence note: The OTP patterns recommended here (supervision trees, Registry PubSub, ETS for shared state, GenServer for lifecycle) are well-established Elixir idioms. The specific topology (rest_for_one top level, one_for_all for connections, one_for_one for plugins) is an architectural decision informed by the failure mode analysis and the reference implementations, not a pattern found in external sources. MEDIUM confidence on the exact topology -- may need adjustment when real failure modes are encountered during implementation.
