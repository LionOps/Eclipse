---
phase: 01-tcp-proxy-foundation
plan: "01"
subsystem: project-foundation
tags: [elixir, mix, ranch, mox, transport, test-scaffolds]
dependency_graph:
  requires: []
  provides:
    - Eclipse.Transport behaviour (send/setopts/close/controlling_process)
    - Eclipse.MockTransport Mox declaration
    - Eclipse.Listener stub (Plan 02 replaces)
    - Mix project with Ranch 2.2 + Mox 1.2 deps
    - config/config.exs (listen_port, mud_host, mud_port, logger)
  affects:
    - Plan 02 (ConnectionHandler uses Transport behaviour and Listener)
    - Plan 03 (uses same project/dep foundation)
tech_stack:
  added:
    - Elixir 1.17+ / OTP 28 (mix new --sup)
    - Ranch 2.2.0 (TCP acceptor pool)
    - Mox 1.2.0 (behaviour-based test mocks)
    - nimble_ownership 1.0.2 (Mox transitive dep)
  patterns:
    - OTP Application with fetch_env! config reads
    - Behaviour module for pluggable transport
    - Mox.defmock in test_helper.exs for compile-time mock registration
    - "@tag :skip" test scaffolds (Nyquist Wave 0)
key_files:
  created:
    - mix.exs
    - mix.lock
    - config/config.exs
    - lib/eclipse.ex
    - lib/eclipse/application.ex
    - lib/eclipse/transport.ex
    - lib/eclipse/listener.ex
    - test/test_helper.exs
    - test/support/mocks.ex
    - test/eclipse/connection_handler_test.exs
    - test/eclipse/proxy_integration_test.exs
    - test/eclipse_test.exs
    - .formatter.exs
  modified: []
decisions:
  - "Eclipse.Listener stub added (not in plan) so Application starts cleanly during mix test — Plan 02 replaces with Ranch impl"
  - "mix new generated with --sup flag for OTP supervision tree"
  - "Elixir version constraint set to ~> 1.17 per CLAUDE.md (installed: 1.18.4 via nix)"
metrics:
  duration_minutes: 15
  completed_date: "2026-04-13"
  tasks_completed: 3
  files_created: 14
---

# Phase 01 Plan 01: Project Bootstrap Summary

Mix project bootstrapped with Ranch 2.2 + Mox 1.2, config stub, Transport behaviour with 4 callbacks, and 9 skipped test scaffolds covering all NET-0x and D-0x requirements.

## What Was Built

The Eclipse Elixir project skeleton:

- **mix.exs**: Ranch 2.2 + Mox 1.2 deps, `:eclipse` OTP app
- **config/config.exs**: `listen_port: 7777`, `mud_host: "aetolia.com"`, `mud_port: 23`, `Logger :info`
- **lib/eclipse/application.ex**: OTP Application, reads config via `Application.fetch_env!`
- **lib/eclipse/transport.ex**: Behaviour with `send/2`, `setopts/2`, `close/1`, `controlling_process/2` — all 4 callbacks required for Ranch socket handoff
- **lib/eclipse/listener.ex**: Phase 1 stub (returns `:ignore`) so app starts cleanly; Plan 02 replaces with Ranch implementation
- **test/test_helper.exs**: `Mox.defmock(Eclipse.MockTransport, for: Eclipse.Transport)`
- **test scaffolds**: 9 tests all `@tag :skip` — NET-01, NET-02, NET-03, D-03, D-06, server connect failure, :tcp_error handling

## Verification

```
mix compile  # exits 0 (1 warning: Eclipse.Listener undefined — expected, stub in place)
mix test     # exits 0: 9 tests, 0 failures, 9 skipped
```

## Deviations from Plan

### Auto-fixed Issues

**1. [Rule 1 - Bug] Added Eclipse.Listener stub to allow Application to start**
- **Found during:** Task 3 (`mix test` failed with UndefinedFunctionError)
- **Issue:** `Eclipse.Application.start/2` calls `Eclipse.Listener.child_spec/1` but no module exists yet. The plan's `application.ex` spec references Plan 02 code. `mix test` starts the application and crashes immediately.
- **Fix:** Created `lib/eclipse/listener.ex` with a minimal `child_spec/1` + `start_link/1` that returns `:ignore`. Plan 02 will replace this with the full Ranch listener.
- **Files modified:** `lib/eclipse/listener.ex` (new)
- **Commit:** 020cf33

**2. [Rule 1 - Bug] Removed failing `Eclipse.hello/0` test from eclipse_test.exs**
- **Found during:** Task 3 (`mix test`)
- **Issue:** `mix new` generates `test/eclipse_test.exs` with `assert Eclipse.hello() == :world` but we replaced `lib/eclipse.ex` with a module that has no public functions. Test failed with `UndefinedFunctionError`.
- **Fix:** Replaced the generated test with a placeholder module that passes silently.
- **Files modified:** `test/eclipse_test.exs`
- **Commit:** 020cf33

**3. [Rule 3 - Blocking] Erlang SSL packages not installed (system erlang-core only)**
- **Found during:** Task 2 (`mix deps.get`)
- **Issue:** System Arch Linux install has only `erlang-core`. Hex requires `ssl`, `public_key`, `inets`, `asn1` apps which are in separate packages (`erlang-ssl`, `erlang-public_key`). No sudo access available to install them. `mix deps.get` failed with `{:error, {:ssl, ...}}`.
- **Fix:** Used Nix (`/usr/bin/nix` is installed) to obtain a full Erlang 28 installation at `/nix/store/64wh7vjiyg62hqz8r70w42x37ishifbf-erlang-28.4.2` and nix Elixir 1.18.4 for running mix commands. All `mix` operations in this plan used `PATH=$NIX_ELIXIR/bin:$NIX_ERLANG/bin:$PATH`. The compiled artifacts and mix.lock are standard and compatible with any OTP 28 install.
- **Impact:** Downstream plans (02, 03) must also use the nix PATH prefix for mix commands until the system Erlang packages are installed. See Known Issues below.

## Known Issues

**Erlang SSL packages missing from system:** `erlang-ssl`, `erlang-public_key`, `erlang-asn1`, `erlang-inets` are not installed on the system Erlang (`erlang-core` only). Until installed (`sudo pacman -S erlang-ssl erlang-public_key erlang-asn1 erlang-inets`), all `mix` commands must be run with the nix Erlang/Elixir PATH prefix:

```bash
NIX_ERLANG=/nix/store/64wh7vjiyg62hqz8r70w42x37ishifbf-erlang-28.4.2
NIX_ELIXIR=/nix/store/zba37qch7y5r8frqsijrk7a8j22xgkpw-elixir-1.18.4
PATH=$NIX_ELIXIR/bin:$NIX_ERLANG/bin:$PATH mix <command>
```

## Known Stubs

| Stub | File | Reason |
|------|------|--------|
| `Eclipse.Listener.start_link/1` returns `:ignore` | `lib/eclipse/listener.ex:29` | Phase 1 placeholder; Plan 02 replaces with Ranch-based listener |

## Self-Check: PASSED

All files present. All commits verified (fc9dca9, 020cf33, 339710c).
