# Phase 1: TCP Proxy Foundation - Context

**Gathered:** 2026-04-13
**Status:** Ready for planning

<domain>
## Phase Boundary

A running Elixir application that a MUD client (e.g., Mudlet) can connect to, which in turn connects to a MUD server, with raw bytes flowing bidirectionally. No protocol parsing, no plugins, no logic — pure TCP forwarding. Success is: connect Mudlet to the proxy, log into Aetolia, and play normally.

Requirements in scope: NET-01, NET-02, NET-03.

</domain>

<decisions>
## Implementation Decisions

### Connection process model
- **D-01:** Single GenServer (`ConnectionHandler`) owns both the client socket and the server socket. One process = one connection.
- **D-02:** Client controls when the server connection is established. The proxy accepts a client connection first; only then does it connect to the MUD server. The server connection is not established speculatively.
- **D-03:** Client disconnect triggers server disconnect — the handler shuts down both sides cleanly.

### Startup configuration (Phase 1 stub)
- **D-04:** Server host/port and listen port are read from `config/config.exs` using standard Elixir application config (`Application.fetch_env!/2`). No profile system yet.
- **D-05:** Config keys: `listen_port` (default `7777`), `mud_host`, `mud_port`. These are intentionally temporary — Phase 4 profiles will replace most or all of what lives in `config.exs`.

### Disconnection behavior
- **D-06:** Server drop → clean shutdown of both sides and exit the handler process. Supervisor restarts the listener, ready for a new client connection. No reconnect logic in Phase 1.
- **D-07:** No client notification on server drop in Phase 1 (plain shutdown). A later phase should add an inline text notification to the client before closing — but confirm with user at that time, preference may change.

### Testing
- **D-08:** ExUnit tests with mock TCP sockets. Tests should verify: listener starts, client connection is accepted, bytes forwarded server-to-client and client-to-server, clean shutdown on disconnect.

### Claude's Discretion
- OTP supervision tree structure (Ranch listener → ConnectionSupervisor → ConnectionHandler shape)
- Mix project name and module namespace (suggest `Eclipse`)
- Logger verbosity for raw byte forwarding
- Exact ExUnit mock/stub approach for TCP sockets

</decisions>

<specifics>
## Specific Ideas

- The proxy should be transparent at this stage — connecting Mudlet to the proxy should feel identical to connecting Mudlet directly to the MUD server.
- `config.exs` values are a temporary stub. When Phase 4 introduces profiles, the profile system should own server host/port (and likely listen port). Design `config.exs` to be easily superseded.

</specifics>

<canonical_refs>
## Canonical References

**Downstream agents MUST read these before planning or implementing.**

### Project requirements and constraints
- `.planning/REQUIREMENTS.md` §NET-01, NET-02, NET-03 — The three requirements this phase must satisfy
- `.planning/PROJECT.md` §Constraints — Tech stack constraints (Elixir/OTP, gen_tcp, Ranch, local proxy deployment)
- `CLAUDE.md` §Technology Stack — Locked technology decisions: Ranch 2.1 for TCP acceptor pool, `:gen_tcp` for raw sockets, OTP GenServer/Supervisor for lifecycle

### Reference implementations
- `the reference proxy source` — Python async proxy reference. Connection lifecycle and socket management patterns (see `refproxy/core/` or equivalent). Useful for understanding how a working proxy structures its connection handler, even though Eclipse uses Elixir/OTP instead of Python asyncio.

### No external specs
No ADRs or design docs beyond the above. All Phase 1 decisions are captured in this file.

</canonical_refs>

<code_context>
## Existing Code Insights

### Reusable Assets
- None — fresh project, no existing code.

### Established Patterns
- None yet — Phase 1 establishes the baseline patterns all future phases will follow.

### Integration Points
- `config/config.exs` → ConnectionHandler reads `mud_host`, `mud_port`, `listen_port` at startup
- Ranch listener → ConnectionHandler (Ranch calls `start_link/4` on the handler module)
- Phase 2 will extend ConnectionHandler to add telnet parsing on top of the byte stream

</code_context>

<deferred>
## Deferred Ideas

- **Client notification on server drop** — Sending an inline text line to the client before closing (e.g., `[Eclipse] Server disconnected`). User wants this in a later phase but wants to confirm the approach at that time.
- **Reconnect logic** — Auto-reconnecting to the MUD server after a drop. Not in Phase 1; may or may not be added in a later phase.

</deferred>

---

*Phase: 01-tcp-proxy-foundation*
*Context gathered: 2026-04-13*
