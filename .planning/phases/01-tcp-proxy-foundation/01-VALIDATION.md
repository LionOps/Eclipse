---
phase: 1
slug: tcp-proxy-foundation
status: draft
nyquist_compliant: true
wave_0_complete: true
created: 2026-04-13
---

# Phase 1 — Validation Strategy

> Per-phase validation contract for feedback sampling during execution.

---

## Test Infrastructure

| Property | Value |
|----------|-------|
| **Framework** | ExUnit (bundled with Elixir) |
| **Config file** | `test/test_helper.exs` — Wave 0 creates |
| **Quick run command** | `mix test` |
| **Full suite command** | `mix test --cover` |
| **Estimated runtime** | ~5 seconds |

---

## Sampling Rate

- **After every task commit:** Run `mix test`
- **After every plan wave:** Run `mix test --cover`
- **Before `/gsd-verify-work`:** Full suite must be green
- **Max feedback latency:** 10 seconds

---

## Per-Task Verification Map

| Task ID | Plan | Wave | Requirement | Threat Ref | Secure Behavior | Test Type | Automated Command | File Exists | Status |
|---------|------|------|-------------|------------|-----------------|-----------|-------------------|-------------|--------|
| 1-01-01 | 01 | 0 | NET-01 | — | N/A | setup | `mix deps.get && mix compile` | ❌ W0 | ⬜ pending |
| 1-01-02 | 01 | 1 | NET-01 | — | Ranch listener binds port and accepts connections | unit | `mix test test/eclipse/connection_handler_test.exs` | ❌ W0 | ⬜ pending |
| 1-01-03 | 01 | 1 | NET-02 | — | ConnectionHandler spawns and connects to MUD server | unit | `mix test test/eclipse/connection_handler_test.exs` | ❌ W0 | ⬜ pending |
| 1-01-04 | 01 | 2 | NET-02, NET-03 | — | Bytes forwarded bidirectionally without corruption | integration | `mix test test/eclipse/proxy_integration_test.exs` | ❌ W0 | ⬜ pending |

*Status: ⬜ pending · ✅ green · ❌ red · ⚠️ flaky*

---

## Wave 0 Requirements

- [ ] `test/test_helper.exs` — ExUnit configuration
- [ ] `test/eclipse/connection_handler_test.exs` — stubs for NET-01/NET-02 (Ranch listener + ConnectionHandler)
- [ ] `test/eclipse/proxy_integration_test.exs` — stubs for NET-02/NET-03 (byte forwarding)
- [ ] Elixir + Erlang/OTP installation (required before any mix commands run)

---

## Manual-Only Verifications

| Behavior | Requirement | Why Manual | Test Instructions |
|----------|-------------|------------|-------------------|
| Mudlet connects and user can log into Aetolia through proxy | NET-03 | Requires live MUD server and Mudlet client | 1. Start proxy with `mix run --no-halt`, 2. Connect Mudlet to localhost:7777, 3. Verify MUD login prompt appears, 4. Play normally for 1 minute |

---

## Validation Sign-Off

- [ ] All tasks have `<automated>` verify or Wave 0 dependencies
- [ ] Sampling continuity: no 3 consecutive tasks without automated verify
- [ ] Wave 0 covers all MISSING references
- [ ] No watch-mode flags
- [ ] Feedback latency < 10s
- [ ] `nyquist_compliant: true` set in frontmatter

**Approval:** pending
