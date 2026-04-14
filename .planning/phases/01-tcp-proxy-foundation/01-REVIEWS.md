---
phase: 1
reviewers: [gemini, opencode]
reviewed_at: 2026-04-13T00:00:00Z
plans_reviewed: [01-01-PLAN.md, 01-02-PLAN.md, 01-03-PLAN.md]
---

# Cross-AI Plan Review — Phase 1: TCP Proxy Foundation

## Gemini Review

This review evaluates the implementation plans for **Phase 1: TCP Proxy Foundation** of the Eclipse MUD proxy project.

### 1. Summary
The implementation plan is technically sound, idiomatic to the Elixir/OTP ecosystem, and accurately targets the Phase 1 goals. By utilizing **Ranch 2.2** for connection management and a low-level `gen_server.enter_loop` pattern for the protocol handler, the plan demonstrates a sophisticated understanding of how to avoid common deadlocks during the Ranch handshake. The inclusion of a `Transport` behavior and `Mox` early on ensures the system remains testable despite its heavy reliance on side-effect-heavy TCP operations.

### 2. Strengths
- **Idiomatic Ranch Integration:** Correctly identifies the need for `:proc_lib.spawn_link` and `:gen_server.enter_loop` to handle the asynchronous `ranch:handshake/1` call, preventing the acceptor pool from stalling.
- **Test-Driven Foundation:** Using a `Transport` behavior for `:gen_tcp` abstraction allows for high-confidence unit testing without needing real network listeners for every test case.
- **Security Defaults:** Binding to `127.0.0.1` by default is a "secure by default" posture that prevents accidental exposure of the proxy to the public internet during development.
- **Backpressure Awareness:** Explicit use of `{active: :once}` demonstrates a concern for system stability and prevents the proxy from being overwhelmed by flood attacks from either the server or client.

### 3. Concerns
- **MUD Connection Failure (MEDIUM):** Plan 01-02 mentions connecting to the MUD server after the client connects, but does not explicitly define the behavior if `:gen_tcp.connect` fails (e.g., DNS error, timeout, or connection refused).
- **Missing TCP Options (LOW):** To ensure "raw bytes" flow correctly, both sockets must be opened in `binary` mode with `packet: :raw`. While implied, omitting these from the plan risks a default to list-mode or line-based processing which would break GMCP or telnet negotiations.
- **Blocking Connect Call (MEDIUM):** `:gen_tcp.connect` is a blocking call. If the MUD server host is slow to resolve or connect, the `ConnectionHandler` process will be blocked. Without a specific timeout, this could lead to "zombie" processes if the client disconnects while the proxy is still trying to reach the server.
- **Max Connections Constraint (LOW):** Setting `max_connections: 1` in `Eclipse.Listener` is extremely restrictive. While safe for a single-user proxy, it may lead to frustration during testing if a client doesn't close a socket cleanly and the user tries to reconnect immediately.

### 4. Suggestions
- **Handle Connect Failures:** In `ConnectionHandler.init`, if the MUD connection fails, the process should either send an error message to the client before exiting or simply exit with `:normal` so Ranch can clean up the client socket.
- **Explicit Socket Options:** Ensure the Ranch listener and the outbound `:gen_tcp.connect` both include `[:binary, packet: :raw, active: :once]`.
- **Connection Timeout:** Specify a timeout for the outbound MUD connection (e.g., `5000ms`) to avoid indefinitely hanging handler processes.
- **Dual Socket State:** Ensure the `ConnectionHandler` state clearly distinguishes between the `client_socket` and the `server_socket` to avoid forwarding loops or sending data to the wrong destination.
- **Increase Max Connections:** Consider increasing `max_connections` to a small but reasonable number (e.g., `5` or `10`) to allow for multiple test sessions or accidental "double-connections" from a client.

### 5. Risk Assessment
**Overall Risk: LOW**

The technical approach is robust and leverages proven Erlang/OTP patterns for proxying. The dependencies (Ranch/Mox) are industry standard. The main risks are "polish" items—specifically how the system handles the failure to reach the upstream MUD server—rather than architectural flaws. If the suggestions regarding connection timeouts and error handling are incorporated into the implementation of Plan 01-02, the phase is highly likely to succeed.

---

## OpenCode Review

### Plan 01-01: Project Bootstrap + Test Scaffolds

**Summary:** Solid foundation setup with proper TDD scaffolding and explicit threat awareness. The Transport behaviour approach enables testability, though the callback interface needs refinement.

**Strengths:**
- Mox integration for mockable TCP abstractions
- Behaviour definition ensures ConnectionHandler will be testable
- Config centralized in config/config.exs with sensible defaults
- Threat model documented and tracked to a later mitigation

**Concerns:**
- **Transport behaviour callbacks incomplete (MEDIUM):** `send/2, setopts/2, close/1` don't cover all socket operations needed. Missing `recv/3` for reading, and `controlling_process/2` for socket ownership transfer required by Ranch.
- **No logging setup (LOW):** Mix project generated without Logger configuration — debugging connection issues in Phase 1 will require manual `IO.inspect` or `Logger` calls that weren't planned.

**Suggestions:**
- Add `recv/3, controlling_process/2` to Transport behaviour callbacks
- Include `Logger` as a dependency in mix.exs even if only using default config initially

---

### Plan 01-02: Ranch Listener + ConnectionHandler

**Summary:** Core implementation is architecturally sound. Uses the correct Ranch protocol pattern (proc_lib + enter_loop) to avoid acceptor deadlock. Most implementation details are correct, but error handling for the deferred server connect is a significant gap.

**Strengths:**
- Correct Ranch protocol pattern: `spawn_link` → `ranch:handshake` → `enter_loop`
- `active: :once` mode correctly chosen for backpressure
- `ip: {127,0,0,1}` binding mitigates the 0.0.0.0 threat from Plan 01-01
- Connection cleanup on disconnect is explicit
- Task breakdown (listener vs handler) is appropriate

**Concerns:**
- **Server connect failure unhandled (HIGH):** When `gen_tcp.connect` to the MUD server fails (refused, DNS timeout, network error), there's no plan for handling it. The client is left hanging. Should: close client socket, possibly log the error, shut down cleanly.
- **State structure unspecified (MEDIUM):** ConnectionHandler needs to track both `{client_socket, server_socket}` or named keys. Not documenting this risks inconsistent implementations.
- **No `:tcp_error` handling (MEDIUM):** TCP sockets can emit `{:tcp_error, socket, reason}` — the plan only handles `:tcp_closed`. Error events could leak or cause unhandled messages.
- **Socket option asymmetry (LOW):** Mudlet connects via Ranch (which sets some socket options) but MUD server connect is raw `gen_tcp.connect`. Options may differ. Should verify both sides use `active: :once`.

**Suggestions:**
- Add explicit error clause for `gen_tcp.connect` failure in ConnectionHandler init/start_link
- Document state shape: `%{client: socket, server: socket}` or tuple
- Add `handle_info({:tcp_error, socket, reason}, state)` clause with logging and graceful shutdown

---

### Plan 01-03: Live Mudlet Verification

**Summary:** Appropriate human verification step. Minimal but sufficient for Phase 1 acceptance.

**Strengths:**
- Pre-verification test run ensures code is not obviously broken
- Clear success criteria (login prompt, 1-minute play session)

**Concerns:**
- **No rollback plan (MEDIUM):** If Mudlet verification fails, no explicit procedure for diagnosing. Should have basic connectivity checklist: (1) can `telnet localhost 7777` get a response, (2) does `mix run` log the accept, (3) does connection to aetolia.com:23 succeed directly.
- **No stress testing (LOW):** 1-minute play session won't catch race conditions or resource leaks.

**Suggestions:**
- Add a pre-flight checklist as a comment in the verification task description

---

### Overall Risk Assessment

| Dimension | Rating | Justification |
|-----------|--------|---------------|
| Completeness | MEDIUM | Missing server-connect-failure path is a critical gap |
| Correctness | MEDIUM | Ranch pattern correct, but TCP error handling incomplete |
| Security | LOW | 127.0.0.1 binding limits exposure; Phase 1 has no auth by design |
| Testability | LOW | Mox mocks + integration test scaffold covers the essentials |
| Scope | LOW | Features match phase goal precisely; no creep detected |

**Overall Risk: MEDIUM**

---

## Consensus Summary

### Agreed Strengths
*(raised by both reviewers)*

- **Correct Ranch pattern** — `:proc_lib.spawn_link` + `:gen_server.enter_loop` is the right approach to avoid handshake deadlock. Both reviewers recognized this as a non-trivial, correctly implemented detail.
- **`active: :once` backpressure** — Both called out the choice of `active: :once` mode as a strength for system stability.
- **Security-first binding** — `ip: {127,0,0,1}` was praised by both as a secure default that prevents local network exposure.
- **Transport behaviour for testability** — Both noted the Mox/Transport abstraction as enabling high-confidence unit testing.

### Agreed Concerns
*(highest priority — raised by both reviewers)*

1. **Server connect failure unhandled** *(Gemini: MEDIUM, OpenCode: HIGH)* — The most critical agreed concern. When `:gen_tcp.connect` to `aetolia.com:23` fails (DNS timeout, connection refused, network down), the ConnectionHandler has no error path. The client socket is left open with no feedback. Fix: add an explicit error match on `:gen_tcp.connect` result and close the client socket cleanly before returning `{:stop, :normal}`.

2. **Explicit socket options needed** *(both: LOW)* — Both recommend ensuring `[:binary, packet: :raw, active: :once]` is explicitly declared on both the Ranch listener socket opts and the outbound `:gen_tcp.connect` opts. Phase 2 will add telnet parsing that depends on receiving raw binary data — getting this wrong in Phase 1 will break Phase 2.

3. **`:tcp_error` handling missing** *(OpenCode: MEDIUM, implicit in Gemini)* — `handle_info({:tcp_error, socket, reason})` is not planned. Unhandled messages in a GenServer produce warning logs but don't crash — they silently accumulate. Should be handled explicitly with logging and clean shutdown.

### Divergent Views

- **Overall risk rating** — Gemini rates Phase 1 LOW risk overall; OpenCode rates it MEDIUM. The difference is weight given to the server-connect-failure gap. Gemini sees it as a polish item; OpenCode treats it as architecturally significant. Recommend treating it as MEDIUM since Phase 1's success criterion #3 ("play normally") requires a working server connection path including failure handling.

- **Transport behaviour scope** — OpenCode recommends adding `recv/3` and `controlling_process/2` to the Transport behaviour; Gemini does not mention this. Note: `active: :once` mode does not use `recv/3` (data arrives via `handle_info`), so `recv/3` is likely not needed in Phase 1. `controlling_process/2` may be needed for Ranch socket handoff — worth verifying against Ranch 2.2 docs before adding.

- **max_connections: 1** — Gemini flags this as potentially frustrating during testing (LOW); OpenCode doesn't mention it. Reasonable to keep `max_connections: 1` for Phase 1 (single-user proxy by design) but add a comment explaining the rationale.

---

*To incorporate this feedback: `/gsd-plan-phase 1 --reviews`*
