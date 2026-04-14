# Requirements: Eclipse

**Defined:** 2026-04-12
**Core Value:** A reliable, extensible proxy with a plugin architecture that enables game automation without being limited by client-side performance or language constraints.

## v1 Requirements

Requirements for initial release. Each maps to roadmap phases.

### Networking & Protocol

- [ ] **NET-01**: Proxy accepts TCP connections from a MUD client on a configurable local port
- [ ] **NET-02**: Proxy establishes TCP connection to a MUD server (host:port from profile)
- [ ] **NET-03**: Bidirectional data forwarding — bytes flow server-to-client and client-to-server
- [ ] **NET-04**: Telnet option negotiation (WILL/WONT/DO/DONT) for GMCP, MCCP2, EOR, TTYPE, NAWS
- [ ] **NET-05**: MCCP2 decompression with correct mid-packet boundary handling
- [ ] **NET-06**: GMCP subnegotiation parsing — extract header and JSON body from telnet subneg
- [ ] **NET-07**: GMCP forwarding — pass GMCP to client and allow plugins to send GMCP to both directions
- [ ] **NET-08**: Line splitting on \r\n with prompt detection via IAC GA / IAC EOR
- [ ] **NET-09**: ANSI escape sequence handling — strip for trigger matching, preserve for client output
- [ ] **NET-10**: IEx remote shell access to the running proxy for live debugging

### Plugin System

- [ ] **PLG-01**: Plugin framework with OTP supervision — each plugin runs as a supervised process
- [ ] **PLG-02**: Plugin crash isolation — a crashing plugin restarts without affecting proxy or other plugins
- [ ] **PLG-03**: Plugin lifecycle — load, start, stop, unload with clean state management
- [ ] **PLG-04**: Plugin configuration — per-plugin config with defaults, overridable per-profile
- [ ] **PLG-05**: Profile system — per-character profiles with server, port, plugin list, and config
- [ ] **PLG-06**: Signal/event/PubSub system — plugins subscribe to typed events (GMCP, lines, state changes)
- [ ] **PLG-07**: Hot code reloading — reload plugin modules without dropping the telnet connection
- [ ] **PLG-08**: File-watching — auto-reload plugins when source files change during development
- [ ] **PLG-09**: ETS shared state — plugins publish state to named ETS tables, other plugins read freely
- [ ] **PLG-10**: Plugin dependency declarations — plugins declare dependencies, load order enforced
- [ ] **PLG-11**: Plugin behaviour/contract — standard callbacks for init, handle events, cleanup

### Stream Processing

- [ ] **STR-01**: Dual-direction processing pipelines — separate server-to-client and client-to-server
- [ ] **STR-02**: Plugins declare which pipeline(s) they subscribe to
- [ ] **STR-03**: Pipeline priority ordering — plugins process in declared order, each sees output of previous
- [ ] **STR-04**: Pipeline operations — plugins can pass through, gag (remove), edit, or inject lines
- [ ] **STR-05**: Regex trigger engine — fire callbacks on matching game output (regex, exact, starts-with)
- [ ] **STR-06**: Alias system — match client input patterns and expand/replace before sending to server
- [ ] **STR-07**: Proxy command layer — intercept commands meant for the proxy (not forwarded to server)
- [ ] **STR-08**: Multi-line trigger chains — match sequences of lines with optional gaps (then/then_maybe)
- [ ] **STR-09**: Named pattern substitutions — reusable regex fragments (e.g., (?&target)) across triggers
- [ ] **STR-10**: Highlighter pipeline — modify output text (colorize, annotate) before sending to client
- [ ] **STR-11**: Copy-on-write pipeline semantics — crash in a plugin handler passes original data through

### Timers & Scheduling

- [ ] **TMR-01**: Timer system — schedule callbacks at specific intervals or delays independent of prompt cycle
- [ ] **TMR-02**: Prompt-driven evaluation loop — fire evaluation on each prompt for combat/automation decisions
- [ ] **TMR-03**: Timer-based state transitions — auto-toggle state after elapsed time

### Combat & Automation

- [ ] **CMB-01**: Command queuing — wrap game queues (balance, equilibrium, etc.) with echo-tagged tracking
- [ ] **CMB-02**: Queue action callbacks — fire callbacks on queue completion/failure with captured output
- [ ] **CMB-03**: Probabilistic state tracking — track opponent state with confidence scores, not binary flags
- [ ] **CMB-04**: Illusion/deduction handling — detect impossible state combinations, reconcile beliefs
- [ ] **CMB-05**: Behavior tree engine — evaluate JSON-defined BTs with Selector/Sequence/Predicate/Action nodes
- [ ] **CMB-06**: Elixir DSL for complex routes — compiled modules for logic beyond declarative BTs
- [ ] **CMB-07**: Runtime overrides — client commands to adjust combat decisions mid-fight
- [ ] **CMB-08**: Three-layer priority — runtime overrides > Elixir DSL > data-driven BT defaults
- [ ] **CMB-09**: Log capture — record timestamped combat sessions for replay
- [ ] **CMB-10**: Log replay — replay recorded sessions through the route engine
- [ ] **CMB-11**: Divergence detection — compare BT decisions against actual actions, report differences

### Client Communication

- [ ] **CLI-01**: Pluggable transport protocol interface for proxy-to-client data
- [ ] **CLI-02**: Inline text injection transport — inject formatted lines for client-side triggers to capture
- [ ] **CLI-03**: GMCP transport — send structured data via GMCP for client consumption

### Persistence

- [ ] **PER-01**: Persistent profiles — character profiles survive proxy restarts
- [ ] **PER-02**: Persistent plugin config — plugin settings survive restarts
- [ ] **PER-03**: Interactive config updates — client commands (e.g., setmount x) update stored config
- [ ] **PER-04**: Ephemeral runtime state — combat state, connection state reset on restart

## v2 Requirements

Deferred to future release. Tracked but not in current roadmap.

### Game Knowledge

- **KNW-01**: Help system scraper — query game HELP topics and capture structured output
- **KNW-02**: Machine-readable game data — parse help output into structured affliction/skill/class databases
- **KNW-03**: Auto-detection of game changes — detect when help output changes and flag updates

### Advanced Combat

- **ADV-01**: Cross-subtree hints and tags — pass context between BT subtrees (a la the reference BT engine)
- **ADV-02**: Route sharing — export/import BT routes between players
- **ADV-03**: Combat analytics — statistical analysis of combat log patterns

### Quality of Life

- **QOL-01**: Comms plugin — channel/tell management, filtering, history
- **QOL-02**: Defense tracking plugin — defense stack monitoring and auto-reapplication
- **QOL-03**: Prompt enrichment plugin — enhance MUD prompt with proxy-known state

## Out of Scope

| Feature | Reason |
|---------|--------|
| Client UI (Mudlet/Lua) | Separate product — proxy exposes data, client renders |
| Web dashboard | Complexity trap — use IEx remote shell for admin |
| Multi-server connections | Run multiple instances — Unix philosophy |
| MSDP protocol | Not used by IRE games alongside GMCP |
| MXP protocol | Deprecated, pass through to client if present |
| ATCP protocol | Legacy IRE protocol, superseded by GMCP |
| MSSP protocol | Server-to-crawler, not player-relevant |
| Custom scripting language | Elixir IS the scripting language; data-driven via JSON BTs |
| Full combat in core | Combat is a plugin constellation, not core |
| Mobile app | Desktop proxy, mobile not in scope |

## Traceability

Which phases cover which requirements. Updated during roadmap creation.

| Requirement | Phase | Status |
|-------------|-------|--------|
| NET-01 | Phase 1 | Pending |
| NET-02 | Phase 1 | Pending |
| NET-03 | Phase 1 | Pending |
| NET-04 | Phase 2 | Pending |
| NET-05 | Phase 2 | Pending |
| NET-06 | Phase 2 | Pending |
| NET-07 | Phase 2 | Pending |
| NET-08 | Phase 2 | Pending |
| NET-09 | Phase 2 | Pending |
| NET-10 | Phase 2 | Pending |
| PLG-01 | Phase 3 | Pending |
| PLG-02 | Phase 3 | Pending |
| PLG-03 | Phase 3 | Pending |
| PLG-04 | Phase 4 | Pending |
| PLG-05 | Phase 4 | Pending |
| PLG-06 | Phase 7 | Pending |
| PLG-07 | Phase 7 | Pending |
| PLG-08 | Phase 7 | Pending |
| PLG-09 | Phase 4 | Pending |
| PLG-10 | Phase 3 | Pending |
| PLG-11 | Phase 3 | Pending |
| STR-01 | Phase 5 | Pending |
| STR-02 | Phase 5 | Pending |
| STR-03 | Phase 5 | Pending |
| STR-04 | Phase 5 | Pending |
| STR-05 | Phase 6 | Pending |
| STR-06 | Phase 6 | Pending |
| STR-07 | Phase 6 | Pending |
| STR-08 | Phase 6 | Pending |
| STR-09 | Phase 6 | Pending |
| STR-10 | Phase 6 | Pending |
| STR-11 | Phase 5 | Pending |
| TMR-01 | Phase 7 | Pending |
| TMR-02 | Phase 7 | Pending |
| TMR-03 | Phase 7 | Pending |
| CMB-01 | Phase 8 | Pending |
| CMB-02 | Phase 8 | Pending |
| CMB-03 | Phase 9 | Pending |
| CMB-04 | Phase 9 | Pending |
| CMB-05 | Phase 9 | Pending |
| CMB-06 | Phase 9 | Pending |
| CMB-07 | Phase 9 | Pending |
| CMB-08 | Phase 9 | Pending |
| CMB-09 | Phase 10 | Pending |
| CMB-10 | Phase 10 | Pending |
| CMB-11 | Phase 10 | Pending |
| CLI-01 | Phase 8 | Pending |
| CLI-02 | Phase 8 | Pending |
| CLI-03 | Phase 8 | Pending |
| PER-01 | Phase 4 | Pending |
| PER-02 | Phase 4 | Pending |
| PER-03 | Phase 4 | Pending |
| PER-04 | Phase 4 | Pending |

**Coverage:**
- v1 requirements: 53 total
- Mapped to phases: 53
- Unmapped: 0

---
*Requirements defined: 2026-04-12*
*Last updated: 2026-04-12 after roadmap creation*
