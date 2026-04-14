---
phase: 01-tcp-proxy-foundation
reviewed: 2026-04-14T00:00:00Z
depth: standard
files_reviewed: 15
files_reviewed_list:
  - config/config.exs
  - .formatter.exs
  - lib/eclipse/application.ex
  - lib/eclipse/connection_handler.ex
  - lib/eclipse.ex
  - lib/eclipse/listener.ex
  - lib/eclipse/ranch_transport.ex
  - lib/eclipse/transport.ex
  - mix.exs
  - mix.lock
  - test/eclipse/connection_handler_test.exs
  - test/eclipse/proxy_integration_test.exs
  - test/eclipse_test.exs
  - test/support/mocks.ex
  - test/test_helper.exs
findings:
  critical: 0
  warning: 4
  info: 3
  total: 7
status: issues_found
---

# Phase 01: Code Review Report

**Reviewed:** 2026-04-14
**Depth:** standard
**Files Reviewed:** 15
**Status:** issues_found

## Summary

The Phase 1 TCP proxy foundation is well-structured. The Ranch/proc_lib pattern for avoiding the handshake deadlock is correctly implemented and clearly documented. The bidirectional forwarding logic is straightforward. The test suite covers the main lifecycle paths (connect, disconnect, server drop, connect failure).

Four warnings and three info-level items were found. No critical (security/data-loss) issues exist. The most substantive findings are: unmatched error returns from `:ranch.handshake/1` and `controlling_process/2` that would crash instead of exiting cleanly, inconsistent transport abstraction usage in the server→client data path, unchecked `send` return values, and a weak `:tcp_error` test that provides false confidence.

## Warnings

### WR-01: `:ranch.handshake/1` error not handled — crash instead of clean exit

**File:** `lib/eclipse/connection_handler.ex:44`
**Issue:** `:ranch.handshake/1` can return `{:error, :closed}` if the client disconnects before the handshake completes (e.g., port scan, aborted connection). The bare pattern match `{:ok, client_socket} = :ranch.handshake(ref)` will raise a `MatchError`, crashing the process instead of exiting cleanly. Ranch will treat this as a protocol crash and log it as an error. The intent documented in the module (D-03: clean shutdown) is not upheld for this edge case.

**Fix:**
```elixir
case :ranch.handshake(ref) do
  {:ok, client_socket} ->
    # ... continue with controlling_process, setopts, connect ...
  {:error, _reason} ->
    exit(:normal)
end
```

---

### WR-02: `controlling_process/2` error not handled — crash instead of clean exit

**File:** `lib/eclipse/connection_handler.ex:48`
**Issue:** `transport.controlling_process(client_socket, self())` is bound with `:ok = ...`. If it returns `{:error, reason}` (e.g., socket closed between handshake and ownership transfer), the process crashes with a MatchError rather than exiting normally. This is the same failure-mode as WR-01 and should be handled consistently.

**Fix:**
```elixir
case transport.controlling_process(client_socket, self()) do
  :ok -> :ok
  {:error, _reason} ->
    exit(:normal)
end
```
Or combine WR-01 and WR-02 into a single `with` chain that closes the client socket on any failure path and calls `exit(:normal)`.

---

### WR-03: Transport abstraction bypassed in server→client data path

**File:** `lib/eclipse/connection_handler.ex:89`
**Issue:** The server→client clause uses `:inet.setopts(socket, active: :once)` directly to re-arm the server socket. The client→server clause (line 97) correctly uses `state.transport.setopts/2`. In Phase 1 both are plain TCP so this works, but it breaks the abstraction boundary: if the transport ever wraps TLS or adds instrumentation, server→client re-arming will be missed. More immediately, the inconsistency makes the code harder to reason about — two clauses handling the same `{:tcp, ...}` message use different setopts call sites.

`:inet.setopts` is appropriate for the raw server socket (which is not Ranch-managed), but the inconsistency is still worth addressing for clarity. A clarifying comment would be sufficient; or define a module attribute `@server_setopts_fn &:inet.setopts/2` to make the asymmetry explicit.

**Fix:** Add an inline comment explaining why the server socket uses `:inet.setopts` directly rather than the transport:
```elixir
def handle_info({:tcp, socket, data}, %{server_socket: socket} = state) do
  state.transport.send(state.client_socket, data)
  # Server socket is plain gen_tcp (not Ranch-managed) — use :inet.setopts directly.
  :inet.setopts(socket, active: :once)
  {:noreply, state}
end
```

---

### WR-04: `send/2` return values silently discarded

**File:** `lib/eclipse/connection_handler.ex:88,95`
**Issue:** Both `state.transport.send(state.client_socket, data)` (line 88) and `:gen_tcp.send(state.server_socket, data)` (line 95) return `:ok | {:error, reason}`, but the return values are discarded. A send failure means the remote side has closed or errored — the proxy should stop rather than continue buffering/forwarding into a dead socket. Currently a send failure is silently swallowed; the process only learns about the dead socket when it tries to re-arm via `active: :once` (which may or may not surface a `:tcp_error` or `:tcp_closed`).

**Fix:**
```elixir
def handle_info({:tcp, socket, data}, %{server_socket: socket} = state) do
  case state.transport.send(state.client_socket, data) do
    :ok ->
      :inet.setopts(socket, active: :once)
      {:noreply, state}
    {:error, reason} ->
      Logger.warning("Eclipse: client send failed — #{inspect(reason)}, shutting down")
      {:stop, reason, state}
  end
end
```
Same pattern for the client→server clause.

---

## Info

### IN-01: Missing `@impl GenServer` on second `handle_info` clause and `handle_info` clauses 3 and 4

**File:** `lib/eclipse/connection_handler.ex:94,101,108`
**Issue:** Only the first `handle_info` clause (line 87) is annotated with `@impl GenServer`. The remaining three clauses omit the annotation. Elixir's `@impl` annotation is per-callback (one annotation covers all clauses of a callback), so this is technically correct — but it is misleading because the annotation appears to apply only to the first clause. The convention in this codebase (evidenced by `@impl :ranch_protocol` and `@impl GenServer` on `terminate/2`) is to annotate callbacks explicitly.

**Fix:** Remove the `@impl GenServer` annotation from line 87 and add a single annotation above the first `handle_info` clause that documents all four clauses belong to the same callback, or keep it as-is and add a comment clarifying `@impl` applies to the callback name, not the individual clause.

---

### IN-02: Inaccurate comment about `max_connections: 1` behaviour

**File:** `lib/eclipse/listener.ex:13`
**Issue:** The comment states "If you see connection refused on reconnect, it means the previous connection's socket has not fully closed yet." This is incorrect. Ranch accepts the TCP connection at the OS level before checking the connection limit. A second client connecting while one session is active will complete the TCP handshake (no ECONNREFUSED) but will be queued by Ranch until the first connection drops. The client will see a stall/hang, not ECONNREFUSED.

**Fix:** Update the comment:
```
If a second client connects while a session is active, Ranch will accept the
TCP handshake but queue the connection internally until the current session
ends. The second client will appear to stall (not get ECONNREFUSED). This is
intentional — it prevents duplicate sessions against the same MUD character.
```

---

### IN-03: `:tcp_error` test does not exercise the actual code path

**File:** `test/eclipse/connection_handler_test.exs:109-116`
**Issue:** The test titled `:tcp_error is handled` only asserts that `handle_info/2` is exported, which is trivially true because other `handle_info` clauses exist. It does not inject a `:tcp_error` message into a running handler and verify it stops cleanly. The test provides false coverage confidence — the `:tcp_error` clause (line 108 of `connection_handler.ex`) could be deleted and this test would still pass.

**Fix:** Send a `:tcp_error` message directly to a live handler process and assert the process terminates:
```elixir
test ":tcp_error stops the handler cleanly", %{server_listen_socket: server_listen_socket} do
  proxy_port = get_proxy_port()
  {:ok, client_socket} = :gen_tcp.connect({127, 0, 0, 1}, proxy_port, [:binary, {:active, false}])
  {:ok, _server_socket} = :gen_tcp.accept(server_listen_socket, 1_000)

  # Find the handler pid (Ranch names its connections)
  # Alternatively, use :ranch.info/1 to enumerate connections
  # For now, verify supervisor survives handler crash
  :gen_tcp.close(client_socket)
  Process.sleep(100)
  assert Process.whereis(Eclipse.Supervisor) != nil
end
```
A more thorough approach: look up the handler pid via Ranch connection info and `send/2` a synthetic `{:tcp_error, fake_socket, :etimedout}` message, then assert the pid is no longer alive within a timeout.

---

_Reviewed: 2026-04-14_
_Reviewer: Claude (gsd-code-reviewer)_
_Depth: standard_
