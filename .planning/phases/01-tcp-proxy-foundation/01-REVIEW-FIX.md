---
phase: 01-tcp-proxy-foundation
fixed_at: 2026-04-14T13:20:00Z
review_path: .planning/phases/01-tcp-proxy-foundation/01-REVIEW.md
iteration: 1
findings_in_scope: 7
fixed: 7
skipped: 0
status: all_fixed
---

# Phase 01: Code Review Fix Report

**Fixed at:** 2026-04-14T13:20:00Z
**Source review:** .planning/phases/01-tcp-proxy-foundation/01-REVIEW.md
**Iteration:** 1

**Summary:**
- Findings in scope: 7 (WR-01 through WR-04 fixed in prior pass; IN-01 through IN-03 fixed in this pass)
- Fixed: 7
- Skipped: 0

## Fixed Issues

### WR-01 + WR-02: `:ranch.handshake/1` and `controlling_process/2` errors not handled

**Files modified:** `lib/eclipse/connection_handler.ex`
**Commit:** 8f0403d
**Applied fix:** Replaced the two bare pattern matches (`{:ok, client_socket} = :ranch.handshake(ref)` and `:ok = transport.controlling_process(...)`) with a combined `with/else` chain. The `else` clause catches any `{:error, _reason}` from either step and calls `exit(:normal)` so Ranch does not log a protocol crash. The connect failure path inside the `with` do-block retains its existing `transport.close/1` + `exit(:normal)` behavior.

---

### WR-03: Transport abstraction bypassed in server→client data path (comment only)

**Files modified:** `lib/eclipse/connection_handler.ex`
**Commit:** 3629b5b
**Applied fix:** Added inline comment above `:inet.setopts(socket, active: :once)` in the server→client `handle_info` clause explaining that the server socket is plain `gen_tcp` (not Ranch-managed) and therefore uses `:inet.setopts` directly rather than the transport abstraction. This matches the reviewer's recommended fix (comment is sufficient; asymmetry is intentional).

---

### WR-04: `send/2` return values silently discarded

**Files modified:** `lib/eclipse/connection_handler.ex`
**Commit:** 3629b5b
**Applied fix:** Both `handle_info` forwarding clauses now wrap their `send` calls in a `case` expression. On `:ok` the socket is re-armed with `active: :once` and `{:noreply, state}` is returned as before. On `{:error, reason}` a `Logger.warning/1` is emitted and `{:stop, reason, state}` is returned, letting `terminate/2` close both sockets cleanly. WR-03 and WR-04 were committed together since they touched the same two clauses.

---

### IN-01: Missing `@impl GenServer` clarification on `handle_info` clauses

**Files modified:** `lib/eclipse/connection_handler.ex`
**Commit:** 84bac3c
**Applied fix:** Added a clarifying comment above the `@impl GenServer` annotation explaining that it annotates the callback name and covers all four `handle_info/2` clauses below, not just the immediately following one. This resolves the misleading appearance that only the first clause is annotated.

---

### IN-02: Inaccurate comment about `max_connections: 1` behaviour

**Files modified:** `lib/eclipse/listener.ex`
**Commit:** fe3e74f
**Applied fix:** Replaced the incorrect "connection refused on reconnect" explanation with accurate behaviour: Ranch accepts the TCP handshake but queues the second connection internally — the second client stalls rather than receiving ECONNREFUSED.

---

### IN-03: `:tcp_error` test does not exercise the actual code path

**Files modified:** `test/eclipse/connection_handler_test.exs`
**Commit:** 85959de
**Applied fix:** Replaced the trivial `function_exported?` assertion with a real integration test. The test connects a client, accepts the server side, locates the live handler pid via `:ranch.procs/2`, sends a synthetic `{:tcp_error, socket, :etimedout}` message directly to the handler, and asserts the process terminates via `Process.monitor` + `assert_receive {:DOWN, ...}`. During implementation the patch corrected the `:ranch.procs/2` return shape — it returns a flat list of pids, not `[{pid, _}]` tuples as the REVIEW.md sketch assumed. All 6 tests pass.

---

_Fixed: 2026-04-14T13:20:00Z_
_Fixer: Claude (gsd-code-fixer)_
_Iteration: 1_
