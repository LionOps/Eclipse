---
phase: 2
slug: telnet-protocol-layer
status: audited
nyquist_compliant: true
wave_0_complete: true
created: 2026-04-17
reconstructed_from: git-history + codebase (planning artifacts deleted as transient)
---

# Phase 2 — Validation Strategy

> Validation contract reconstructed from ROADMAP requirements, implementation files, and test suite.
> Phase executed via commit `fe34d92 Phase 02: Telnet Protocol Layer (#6)`.

---

## Test Infrastructure

| Property | Value |
|----------|-------|
| **Framework** | ExUnit (bundled), StreamData (property tests) |
| **Config file** | `mix.exs` — ExUnit started in `test/test_helper.exs` |
| **Quick run command** | `mix test --only unit` |
| **Full suite command** | `mix test` |
| **Coverage command** | `mix test --cover` |
| **Estimated runtime** | ~0.4 seconds (89 tests) |

---

## Sampling Rate

- **After every task commit:** Run `mix test --only unit`
- **After every plan wave:** Run `mix test`
- **Before `/gsd-verify-work`:** Full suite must be green
- **Max feedback latency:** ~5 seconds

---

## Per-Task Verification Map

> Tasks reconstructed from requirements. No PLAN.md files exist (deleted as transient artifacts).

| Requirement | Description | Test Type | Test File | Automated Command | Status |
|-------------|-------------|-----------|-----------|-------------------|--------|
| NET-04 | Telnet option negotiation (WILL/WONT/DO/DONT) for GMCP, MCCP2, EOR, TTYPE, NAWS | unit + integration | `test/eclipse/telnet_parser_test.exs`, `test/eclipse/connection_handler_test.exs` | `mix test --only unit` | ✅ green |
| NET-05 | MCCP2 decompression with correct mid-packet boundary handling | unit | `test/eclipse/telnet_parser_test.exs` | `mix test --only unit` | ✅ green |
| NET-06 | GMCP subnegotiation parsing — extract header and JSON body | unit | `test/eclipse/gmcp_parser_test.exs` | `mix test --only unit` | ✅ green |
| NET-07 | GMCP forwarding — pass GMCP to client | integration | `test/eclipse/connection_handler_test.exs` | `mix test` | ✅ green |
| NET-07 (plugin-send) | Allow plugins to send GMCP to both directions | manual | — | — | ⬜ manual-only (Phase 3 prerequisite) |
| NET-08 | Line splitting on `\r\n` with prompt detection via IAC GA / IAC EOR | unit | `test/eclipse/line_buffer_test.exs`, `test/eclipse/telnet_parser_test.exs` | `mix test --only unit` | ✅ green |
| NET-09 | ANSI escape sequence handling — strip for trigger matching, preserve for client output | unit | `test/eclipse/line_buffer_test.exs` | `mix test --only unit` | ✅ green |
| NET-10 | IEx remote shell access to the running proxy for live debugging | unit | `test/eclipse/net10_iex_shell_test.exs` | `mix test --only unit` | ✅ green |

*Status: ⬜ pending · ✅ green · ❌ red · ⚠️ flaky*

---

## Wave 0 Requirements

Existing infrastructure covers all phase requirements. All test files were created during phase execution.

---

## Manual-Only Verifications

| Behavior | Requirement | Why Manual | Test Instructions |
|----------|-------------|------------|-------------------|
| Plugins can send GMCP to server and client | NET-07 (plugin-send direction) | Plugin framework (Phase 3) not yet built — no plugin process exists to test send path | After Phase 3: write a test plugin that calls the GMCP send API; verify message arrives at mock server socket |
| Live IEx remote shell attach to running proxy | NET-10 (runtime attach) | Node.start/2 is a global BEAM side-effect; full attach requires a named distributed node | In a dev shell: `iex --name debug@127.0.0.1 --cookie eclipse_dev --remsh eclipse@127.0.0.1` — verify `Eclipse.ConnectionHandler` process is visible |

---

## Coverage Report (2026-04-17)

| Module | Coverage |
|--------|----------|
| Eclipse.TelnetParser | 97.67% |
| Eclipse.GmcpParser | 100.00% |
| Eclipse.LineBuffer | 100.00% |
| Eclipse.ConnectionHandler | 91.55% |
| Eclipse.Listener | 100.00% |
| Eclipse.Transport | 100.00% |
| Eclipse.DataUnit | 100.00% |
| Eclipse.GMCP.Message | 100.00% |
| Eclipse.Telnet | 100.00% |
| **Total** | **92.31%** |

---

## Validation Audit 2026-04-17

| Metric | Count |
|--------|-------|
| Requirements audited | 7 (NET-04 through NET-10) |
| Fully covered | 6 |
| Partial / manual-only | 1 (NET-07 plugin-send direction) |
| Gaps found | 0 automatable gaps |
| Tests passing | 89 / 89 |
| Properties passing | 2 / 2 |

---

## Validation Sign-Off

- [x] All requirements have automated verify or are documented as manual-only
- [x] Sampling continuity: full suite runs green in ~0.4s
- [x] No watch-mode flags in test commands
- [x] Feedback latency < 5s
- [x] `nyquist_compliant: true` set in frontmatter

**Approval:** approved 2026-04-17
