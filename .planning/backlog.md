# Backlog

Items captured but not yet promoted into a phase or quick task. Each
entry should record where it surfaced (PR link, design discussion,
incident) so future-you can judge whether it still earns its keep.

## API ergonomics

- **Document `Eclipse.Plugins.Core.Target` as the canonical set_target API
  for plugin authors.** `set_target/1` and `get_target/0` already exist on
  `Eclipse.Plugins.Core.Target` (lib/eclipse/plugins/core/target.ex).
  Plugins wanting to retarget programmatically should call
  `Eclipse.Plugins.Core.Target.set_target/1` directly — no BT.Loop
  involvement needed. Backlog item is to ensure this is surfaced in
  developer-facing docs so plugin authors don't reach for GMCP or Loop
  internals. Surfaced during Phase 9 UAT (2026-06-09).

- **Inject API: support batched/combined segments.** Surfaced from
  PR 19 review on `lib/eclipse/plugins/ping.ex` (the `on_ping` handler).
  `Eclipse.ConnectionHandler.inject/2` takes a single `%Segment{}`
  today; some plugin patterns will want to inject multiple segments
  atomically — multi-segment Pong, prompt restoration, command
  batching, multi-line replacement responses. Out of scope for v1;
  revisit when a concrete use case demands it. The shape is likely
  `inject/2` accepting a list-or-single segment, with a list emitting
  the segments in order through `handle_info({:inject, _}, state)`
  without interleaving from concurrent senders.
