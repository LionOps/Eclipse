# Phase 1: TCP Proxy Foundation - Research

**Researched:** 2026-04-13
**Domain:** Elixir/OTP TCP proxy, Ranch acceptor pool, gen_tcp bidirectional forwarding
**Confidence:** HIGH

## Summary

Phase 1 establishes the full TCP plumbing: Ranch accepts client connections, a single GenServer (`ConnectionHandler`) owns both the client and server sockets, and raw bytes flow bidirectionally with no protocol interpretation. The technology stack is fully locked in CONTEXT.md and CLAUDE.md — Ranch 2.2, `:gen_tcp`, OTP GenServer/Supervisor.

The primary technical challenge in this phase is not the byte-forwarding itself (trivial) but correctly integrating Ranch's `ranch_protocol` behaviour with a GenServer. Ranch's `handshake/1` call blocks in a way that causes deadlocks when placed inside `GenServer.init/1`. The standard Elixir/OTP solution is `:proc_lib.spawn_link` + `:gen_server.enter_loop/4` — this is the pattern every Ranch+GenServer project uses and must be the baseline pattern established here, since Phase 2 extends this handler.

Ranch 2.2 (released Feb 2025) is the current stable version. The `ranch:child_spec/5` API embeds the listener into the application supervision tree, which is the correct production pattern (not `ranch:start_listener/5` which is standalone).

**Primary recommendation:** Use `:proc_lib.spawn_link` + `:gen_server.enter_loop/4` for the ConnectionHandler, `ranch:child_spec/5` for supervision tree embedding, and `{active: :once}` socket mode for backpressure-safe message delivery.

---

<user_constraints>
## User Constraints (from CONTEXT.md)

### Locked Decisions

- **D-01:** Single GenServer (`ConnectionHandler`) owns both the client socket and the server socket. One process = one connection.
- **D-02:** Client controls when the server connection is established. The proxy accepts a client connection first; only then does it connect to the MUD server. The server connection is not established speculatively.
- **D-03:** Client disconnect triggers server disconnect — the handler shuts down both sides cleanly.
- **D-04:** Server host/port and listen port are read from `config/config.exs` using standard Elixir application config (`Application.fetch_env!/2`). No profile system yet.
- **D-05:** Config keys: `listen_port` (default `7777`), `mud_host`, `mud_port`. These are intentionally temporary — Phase 4 profiles will replace most or all of what lives in `config.exs`.
- **D-06:** Server drop → clean shutdown of both sides and exit the handler process. Supervisor restarts the listener, ready for a new client connection. No reconnect logic in Phase 1.
- **D-07:** No client notification on server drop in Phase 1 (plain shutdown). A later phase should add an inline text notification to the client before closing — but confirm with user at that time, preference may change.
- **D-08:** ExUnit tests with mock TCP sockets. Tests should verify: listener starts, client connection is accepted, bytes forwarded server-to-client and client-to-server, clean shutdown on disconnect.

### Claude's Discretion

- OTP supervision tree structure (Ranch listener → ConnectionSupervisor → ConnectionHandler shape)
- Mix project name and module namespace (suggest `Eclipse`)
- Logger verbosity for raw byte forwarding
- Exact ExUnit mock/stub approach for TCP sockets

### Deferred Ideas (OUT OF SCOPE)

- **Client notification on server drop** — Sending an inline text line to the client before closing (e.g., `[Eclipse] Server disconnected`). User wants this in a later phase but wants to confirm the approach at that time.
- **Reconnect logic** — Auto-reconnecting to the MUD server after a drop. Not in Phase 1; may or may not be added in a later phase.
</user_constraints>

---

<phase_requirements>
## Phase Requirements

| ID | Description | Research Support |
|----|-------------|------------------|
| NET-01 | Proxy accepts TCP connections from a MUD client on a configurable local port | Ranch 2.2 `ranch:child_spec/5` + `ranch_tcp` transport on configurable port from `config.exs` |
| NET-02 | Proxy establishes TCP connection to a MUD server (host:port from profile) | `:gen_tcp.connect/3` called from ConnectionHandler after client connects (D-02 deferred connect) |
| NET-03 | Bidirectional data forwarding — bytes flow server-to-client and client-to-server | `{active: :once}` on both sockets, `handle_info` for `{:tcp, socket, data}`, forward via transport/`:gen_tcp.send` |
</phase_requirements>

---

## Standard Stack

### Core

| Library | Version | Purpose | Why Standard | Source |
|---------|---------|---------|--------------|--------|
| Elixir | ~> 1.17 | Primary language | OTP primitives, supervision, hot reload | [ASSUMED] |
| Ranch | ~> 2.2 | TCP acceptor pool (client-facing listener) | De facto Erlang TCP acceptor, used by Cowboy/Phoenix | [VERIFIED: hex.pm, Feb 2025] |
| `:gen_tcp` | (OTP stdlib) | Server-side TCP connection | Raw socket control, MUD server connection | [ASSUMED - stdlib] |
| `:ranch_tcp` | (Ranch stdlib) | Ranch transport for client socket | Wraps gen_tcp for Ranch protocol interface | [CITED: ninenines.eu/docs/en/ranch/2.2] |

### Supporting (test only)

| Library | Version | Purpose | When to Use |
|---------|---------|---------|-------------|
| Mox | ~> 1.2 | Behaviour-based mocks | Mock Ranch transport for unit tests | [VERIFIED: hex.pm, Aug 2024] |

### Not needed in Phase 1

Jason is not needed (no JSON parsing). FileSystem is not needed (no hot reload). These come in later phases.

**Installation:**
```bash
mix new eclipse --sup
# mix.exs deps:
{:ranch, "~> 2.2"},
{:mox, "~> 1.2", only: :test}
```

**Version verification:** [VERIFIED: hex.pm]
- Ranch 2.2.0 — last updated Feb 17, 2025
- Mox 1.2.0 — last updated Aug 14, 2024

## Architecture Patterns

### Recommended Project Structure
```
eclipse/
├── lib/
│   ├── eclipse/
│   │   ├── application.ex          # OTP Application, starts supervision tree
│   │   ├── listener.ex             # Ranch child_spec wrapper
│   │   └── connection_handler.ex   # ranch_protocol + GenServer, owns both sockets
│   └── eclipse.ex                  # Public API (minimal in Phase 1)
├── config/
│   └── config.exs                  # listen_port, mud_host, mud_port
└── test/
    ├── eclipse/
    │   └── connection_handler_test.exs
    └── test_helper.exs
```

### Pattern 1: Ranch Supervision Tree Embedding

**What:** Use `ranch:child_spec/5` to embed the Ranch listener as a child of the application supervisor. This is the "embedded mode" pattern — listener lifecycle is tied to the OTP application.

**When to use:** Always for production OTP apps. `ranch:start_listener/5` is for REPL/ad-hoc usage.

```elixir
# Source: ninenines.eu/docs/en/ranch/2.2/guide/embedded/
# lib/eclipse/application.ex
defmodule Eclipse.Application do
  use Application

  def start(_type, _args) do
    listen_port = Application.fetch_env!(:eclipse, :listen_port)

    children = [
      Eclipse.Listener.child_spec(port: listen_port)
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Eclipse.Supervisor)
  end
end

# lib/eclipse/listener.ex
defmodule Eclipse.Listener do
  def child_spec(opts) do
    port = Keyword.fetch!(opts, :port)

    :ranch.child_spec(
      __MODULE__,
      :ranch_tcp,
      %{socket_opts: [port: port]},
      Eclipse.ConnectionHandler,
      []
    )
  end
end
```

### Pattern 2: Ranch + GenServer via proc_lib (CRITICAL)

**What:** Ranch calls `start_link/3` on the protocol module. If you call `ranch:handshake/1` inside `GenServer.init/1`, a deadlock occurs — Ranch's acceptor is waiting for the handshake, GenServer's start_link is waiting for init to return, and init is waiting on the handshake. The solution is to spawn via `:proc_lib.spawn_link` and enter the GenServer loop manually with `:gen_server.enter_loop/4`.

**When to use:** Any time you use GenServer as a Ranch protocol handler.

```elixir
# Source: github.com/asciibeats/elixir_ranch (verified pattern)
# lib/eclipse/connection_handler.ex
defmodule Eclipse.ConnectionHandler do
  use GenServer
  @behaviour :ranch_protocol

  # Ranch calls this — must return {:ok, pid}
  def start_link(ref, transport, opts) do
    {:ok, :proc_lib.spawn_link(__MODULE__, :init, [{ref, transport, opts}])}
  end

  # Called by proc_lib — NOT by GenServer machinery
  def init({ref, transport, _opts}) do
    # Handshake here is safe — no GenServer deadlock
    {:ok, client_socket} = :ranch.handshake(ref)
    :ok = transport.setopts(client_socket, active: :once)

    mud_host = Application.fetch_env!(:eclipse, :mud_host)
    mud_port = Application.fetch_env!(:eclipse, :mud_port)
    {:ok, server_socket} = :gen_tcp.connect(mud_host, mud_port, [:binary, active: :once])

    state = %{
      client_socket: client_socket,
      server_socket: server_socket,
      transport: transport
    }

    # Enter the GenServer loop manually — equivalent to GenServer.start_link returning
    :gen_server.enter_loop(__MODULE__, [], state)
  end

  # Server -> Client
  def handle_info({:tcp, socket, data}, %{server_socket: socket} = state) do
    state.transport.send(state.client_socket, data)
    :inet.setopts(socket, active: :once)
    {:noreply, state}
  end

  # Client -> Server
  def handle_info({:tcp, socket, data}, %{client_socket: socket} = state) do
    :gen_tcp.send(state.server_socket, data)
    state.transport.setopts(socket, active: :once)
    {:noreply, state}
  end

  # Either side closed
  def handle_info({:tcp_closed, _socket}, state) do
    {:stop, :normal, state}
  end

  def handle_info({:tcp_error, _socket, reason}, state) do
    {:stop, reason, state}
  end

  def terminate(_reason, state) do
    state.transport.close(state.client_socket)
    :gen_tcp.close(state.server_socket)
    :ok
  end
end
```

### Pattern 3: Active-Once Socket Mode

**What:** Set `{active: :once}` on sockets instead of `{active: true}` (unlimited stream) or `{active: false}` (manual `recv`). With `active: :once`, the socket delivers one message to the process mailbox, then goes passive until you re-enable it with `setopts(socket, active: :once)`.

**Why this matters:** `active: true` can flood the process mailbox under high throughput. `active: false` requires polling with `:gen_tcp.recv`. `active: :once` gives natural backpressure while keeping message-passing semantics.

**For Phase 1:** MUD data volume is low (hundreds of bytes/second), so this is not a performance requirement — it's the correct pattern to establish for Phase 2+ when telnet parsing adds processing per-message.

### Pattern 4: config.exs Structure

```elixir
# config/config.exs
import Config

config :eclipse,
  listen_port: 7777,
  mud_host: "aetolia.com",
  mud_port: 23
```

Read in handler:
```elixir
Application.fetch_env!(:eclipse, :mud_host)   # raises if missing — correct for required config
```

### Anti-Patterns to Avoid

- **`ranch:handshake/1` inside `GenServer.init/1`:** Deadlock. Use `:proc_lib.spawn_link` + `:gen_server.enter_loop/4` instead.
- **`{active: true}` sockets:** Unbounded mailbox flooding under load. Use `active: :once`.
- **`ranch:start_listener/5` in Application.start:** Bypasses OTP supervision. Use `ranch:child_spec/5` and embed in supervisor.
- **Calling `:gen_tcp.connect` speculatively at startup:** Contradicts D-02. Connect to MUD only after client connects.
- **Symmetric transport calls for both sockets:** The client socket is Ranch-managed (`transport.send`, `transport.setopts`). The server socket is plain gen_tcp (`:gen_tcp.send`, `:inet.setopts`). Don't mix them.

## Don't Hand-Roll

| Problem | Don't Build | Use Instead | Why |
|---------|-------------|-------------|-----|
| TCP acceptor pool | Custom accept loop in GenServer | Ranch `ranch:child_spec/5` | Accept loop supervision, connection limits, backpressure handled by Ranch |
| Socket message delivery | Manual `recv` polling loop | `{active: :once}` + `handle_info` | OTP message-passing semantics; cleaner integration with GenServer |
| Connection supervision | Custom process tracking | OTP Supervisor with `:one_for_one` | Process restart is built into the supervision tree |

**Key insight:** Ranch handles everything before `handle_info({:tcp, ...})` fires — accept loop, connection limits, socket handoff, supervision. The ConnectionHandler only needs to forward bytes and track state.

## Common Pitfalls

### Pitfall 1: Ranch + GenServer Deadlock

**What goes wrong:** `ranch:handshake/1` (formerly `ranch:accept_ack/1`) blocks waiting for the Ranch acceptor to release the socket. `GenServer.start_link` blocks waiting for `init/1` to return. Neither returns.

**Why it happens:** Ranch's acceptor stays in a wait state until the protocol process acknowledges the handshake. GenServer's OTP contract requires `init/1` to return `{:ok, state}` before the process is considered started. These two blocking calls cannot coexist inside `init/1`.

**How to avoid:** Use `:proc_lib.spawn_link` + `:gen_server.enter_loop/4`. The `start_link/3` callback returns `{:ok, pid}` immediately (the proc_lib spawn), and then `init/1` runs in the new process without the OTP-level blocking.

**Warning signs:** `start_link` never returns, test hangs indefinitely, Ranch acceptor pool exhausted.

### Pitfall 2: Asymmetric Socket APIs

**What goes wrong:** The client socket is Ranch-managed. Ranch wraps gen_tcp in a transport module (`:ranch_tcp`). Calling `:gen_tcp.send` on the client socket works for plain TCP but bypasses Ranch's transport abstraction, which matters for SSL transports in future phases.

**How to avoid:** Always use `transport.send(client_socket, data)` and `transport.setopts(client_socket, ...)` for the client socket. Use `:gen_tcp.send` and `:inet.setopts` only for the server socket (direct gen_tcp connection).

**Warning signs:** Works in Phase 1 (plain TCP) but breaks when SSL is added; inconsistent socket error handling.

### Pitfall 3: Forgetting to Re-Enable active: :once

**What goes wrong:** After receiving `{:tcp, socket, data}`, the socket goes passive. If you don't call `setopts(socket, active: :once)` in the `handle_info` clause, no further messages arrive. The connection silently stalls.

**How to avoid:** Every `{:tcp, socket, data}` clause must end with `setopts(socket, active: :once)` before returning `{:noreply, state}`.

**Warning signs:** First message delivered, subsequent messages never arrive, connection appears hung.

### Pitfall 4: Server Connection on Proxy Start (Violates D-02)

**What goes wrong:** Connecting to the MUD server inside `Application.start/2` or on listener startup, before a client connects.

**Why it matters:** If no client is present, there's no one to receive MUD data. The connection is wasted and may accumulate state in the MUD server's session.

**How to avoid:** The MUD server `:gen_tcp.connect` call lives in `ConnectionHandler.init/1`, which only runs when Ranch accepts a new client connection.

### Pitfall 5: tcp_closed Not Handled on Both Sockets

**What goes wrong:** ConnectionHandler only handles `{:tcp_closed, socket}` for one socket direction. If the other closes, messages pile up or the handler gets stuck.

**How to avoid:** A single `handle_info({:tcp_closed, _socket}, state)` catch-all clause (as above) handles either socket closing, triggering the same clean shutdown path. Both sockets are closed in `terminate/2`.

## Code Examples

### Complete mix.exs for Phase 1

```elixir
# Source: Elixir stdlib + hex.pm verified versions
defmodule Eclipse.MixProject do
  use Mix.Project

  def project do
    [
      app: :eclipse,
      version: "0.1.0",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Eclipse.Application, []}
    ]
  end

  defp deps do
    [
      {:ranch, "~> 2.2"},
      {:mox, "~> 1.2", only: :test}
    ]
  end
end
```

### ExUnit Test Structure (D-08)

The key challenge for testing Ranch+GenServer is that we need to test the handler logic without the Ranch plumbing. The recommended approach for D-08 is to define a behaviour for the transport module and use Mox to stub it:

```elixir
# Source: Mox pattern from github.com/dashbitco/mox
# test/support/mocks.ex
Mox.defmock(Eclipse.MockTransport, for: Eclipse.Transport)

# lib/eclipse/transport.ex  (behaviour definition)
defmodule Eclipse.Transport do
  @callback send(socket :: port(), data :: binary()) :: :ok | {:error, term()}
  @callback setopts(socket :: port(), opts :: keyword()) :: :ok | {:error, term()}
  @callback close(socket :: port()) :: :ok
end
```

For integration-level testing of the full flow (listener starts, bytes forward), use actual TCP sockets in the test — start the application, connect a test client socket, verify data forwarding:

```elixir
# test/eclipse/connection_handler_test.exs
defmodule Eclipse.ConnectionHandlerTest do
  use ExUnit.Case

  test "forwards bytes from server to client" do
    # Start a mock MUD server on a test port
    # Connect test client to proxy
    # Send data from mock server
    # Assert client receives it
  end
end
```

## State of the Art

| Old Approach | Current Approach | When Changed | Impact |
|--------------|------------------|--------------|--------|
| `ranch:accept_ack/1` | `ranch:handshake/1` | Ranch 2.0 | Function renamed; same semantics, updated all docs |
| `ranch:start_listener/5` (standalone) | `ranch:child_spec/5` (embedded) | Ranch 1.4+ | Embed in OTP supervision tree instead of standalone |
| `{active: true}` sockets | `{active: :once}` | Long-standing best practice | Prevents mailbox flooding under load |

**Deprecated/outdated:**
- `ranch:accept_ack/1`: Renamed to `ranch:handshake/1` in Ranch 2.0. The old name no longer exists in Ranch 2.x.
- Ranch 1.x `start_listener` arity: Ranch 2.x changed the transport options from a list to a map (`%{socket_opts: [...]}` vs `[{:port, N}]`). Community blog posts from pre-2020 show the old list syntax.

## Assumptions Log

| # | Claim | Section | Risk if Wrong |
|---|-------|---------|---------------|
| A1 | Elixir ~> 1.17 is the correct minimum version | Standard Stack | Low — any recent Elixir (1.14+) supports all patterns used here; 1.17 is current stable per CLAUDE.md |
| A2 | `:gen_server.enter_loop/4` accepts the same signature in OTP 27 as in OTP 21+ | Architecture Patterns | Low — this API is stable; breakage would be a major OTP regression |
| A3 | `ranch:child_spec/5` signature unchanged between Ranch 2.1 and 2.2 | Architecture Patterns | Low — confirmed against 2.2 docs; migration guide shows no breaking changes to child_spec |

## Open Questions (RESOLVED)

1. **TCP options for server socket connection**
   - What we know: `:gen_tcp.connect` takes a list of options; `[:binary, active: :once]` is standard
   - What's unclear: Whether Aetolia requires any specific socket options (e.g., `nodelay: true`)
   - Recommendation: Use `[:binary, {:active, :once}]` as baseline; add `{:nodelay, true}` if latency is observable in Phase 1 testing. This can be tuned without a phase change.

2. **Test strategy for full integration vs unit**
   - What we know: D-08 requires ExUnit tests with mock TCP sockets
   - What's unclear: "Mock TCP sockets" could mean (a) Mox behaviour stubs or (b) real localhost TCP connections in tests
   - Recommendation: Use both. Pure unit tests with Mox for handler logic (fast, deterministic). One integration test with real localhost sockets for the "bytes flow end-to-end" requirement. The integration test confirms no Ranch wiring is broken.

## Environment Availability

Elixir is not currently installed on this machine (confirmed: `elixir`, `mix`, `erl` not found). Phase 1 begins by installing Elixir/Erlang — this is expected for a fresh project.

| Dependency | Required By | Available | Version | Fallback |
|------------|------------|-----------|---------|----------|
| Elixir / Mix | All code | No | — | Must install before any tasks |
| Erlang/OTP | Elixir runtime | No | — | Must install before any tasks |
| Node.js | (not required) | Yes | v22.22.2 | — |

**Missing dependencies with no fallback:**
- Elixir + Erlang/OTP must be installed. Recommended: `asdf install elixir 1.17.x` and `asdf install erlang 27.x`, or use system packages. All implementation tasks depend on this being done first.

**Recommended installation task:** Wave 0 should include Elixir/Erlang installation and verification as the first task before any code is written.

## Validation Architecture

### Test Framework

| Property | Value |
|----------|-------|
| Framework | ExUnit (bundled with Elixir) |
| Config file | `test/test_helper.exs` (auto-generated by `mix new --sup`) |
| Quick run command | `mix test` |
| Full suite command | `mix test --cover` |

### Phase Requirements to Test Map

| Req ID | Behavior | Test Type | Automated Command | File Exists? |
|--------|----------|-----------|-------------------|-------------|
| NET-01 | Listener starts and accepts TCP connection on configured port | integration | `mix test test/eclipse/connection_handler_test.exs` | No — Wave 0 |
| NET-02 | Handler connects to MUD server after client connects | unit (Mox) | `mix test test/eclipse/connection_handler_test.exs` | No — Wave 0 |
| NET-03 | Bytes forwarded server-to-client and client-to-server | integration | `mix test test/eclipse/connection_handler_test.exs` | No — Wave 0 |

### Sampling Rate

- **Per task commit:** `mix test`
- **Per wave merge:** `mix test --cover`
- **Phase gate:** Full suite green before `/gsd-verify-work`

### Wave 0 Gaps

- [ ] `test/eclipse/connection_handler_test.exs` — covers NET-01, NET-02, NET-03
- [ ] `test/test_helper.exs` — Mox setup (`Mox.defmock`, `verify_on_exit!`)
- [ ] `test/support/mocks.ex` — mock transport behaviour
- [ ] Framework install: `mix new eclipse --sup` — project does not yet exist; `mix test` not runnable until project is created

## Security Domain

For Phase 1, the proxy is a local TCP forwarder listening on localhost. No authentication, no encryption, no public exposure.

### Applicable ASVS Categories

| ASVS Category | Applies | Standard Control |
|---------------|---------|-----------------|
| V2 Authentication | No | Local-only listener; no auth in Phase 1 |
| V3 Session Management | No | TCP connection is the session; no cookies/tokens |
| V4 Access Control | No | No authorization logic |
| V5 Input Validation | No | Raw byte forwarding — no interpretation or parsing |
| V6 Cryptography | No | Plain TCP; no encryption in Phase 1 |

### Known Threat Patterns for Phase 1 Stack

| Pattern | STRIDE | Standard Mitigation |
|---------|--------|---------------------|
| Unauthorized local proxy access | Spoofing | Bind listener to `127.0.0.1` only, not `0.0.0.0` |
| Connection exhaustion | DoS | Ranch `max_connections` option (default: 1024); Phase 1 expects 1 client |

**Note:** Binding to `127.0.0.1` should be explicit in `socket_opts` in the Ranch child_spec. Leaving it as default `0.0.0.0` exposes the proxy to the local network.

## Sources

### Primary (HIGH confidence)
- [ninenines.eu/docs/en/ranch/2.2/guide/protocols/](https://ninenines.eu/docs/en/ranch/2.2/guide/protocols/) — Ranch protocol handler callbacks, handshake API
- [ninenines.eu/docs/en/ranch/2.2/guide/listeners/](https://ninenines.eu/docs/en/ranch/2.2/guide/listeners/) — `ranch:start_listener/5` and `ranch:child_spec/5` configuration
- [ninenines.eu/docs/en/ranch/2.2/guide/embedded/](https://ninenines.eu/docs/en/ranch/2.2/guide/embedded/) — Embedding Ranch in OTP supervision trees
- [hex.pm/packages/ranch](https://hex.pm/packages/ranch) — Version 2.2.0, last updated Feb 17, 2025
- [hex.pm/packages/mox](https://hex.pm/packages/mox) — Version 1.2.0, last updated Aug 14, 2024
- [hex.pm/packages/jason](https://hex.pm/packages/jason) — Version 1.4.4 (not needed Phase 1)

### Secondary (MEDIUM confidence)
- [github.com/asciibeats/elixir_ranch](https://github.com/asciibeats/elixir_ranch) — Verified `:proc_lib.spawn_link` + `:gen_server.enter_loop` pattern for Ranch+GenServer in Elixir
- the reference proxy reference: `the reference proxy sourcecore/src/refproxy/net.py` and `engine.py` — Confirms deferred connect pattern (D-02): `handle_user_connect` triggers `game.connect`; confirms clean shutdown semantics on both sides

### Tertiary (LOW confidence)
- None — all critical claims verified against official docs or reference implementation

## Metadata

**Confidence breakdown:**
- Standard stack: HIGH — Ranch 2.2.0 verified on hex.pm Feb 2025; Mox 1.2.0 verified Aug 2024
- Architecture patterns: HIGH — Ranch embedded mode and proc_lib/enter_loop verified against official Ranch 2.2 docs and elixir_ranch reference
- Pitfalls: HIGH — handshake deadlock is a documented Ranch+GenServer constraint; active:once is stdlib behavior
- Environment: HIGH — verified no Elixir/Erlang installed on machine

**Research date:** 2026-04-13
**Valid until:** 2026-10-13 (stable ecosystem; Ranch/OTP APIs change infrequently)
