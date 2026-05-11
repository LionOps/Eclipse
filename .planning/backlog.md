# Backlog

Items captured but not yet promoted into a phase or quick task. Each
entry should record where it surfaced (PR link, design discussion,
incident) so future-you can judge whether it still earns its keep.

## API ergonomics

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
