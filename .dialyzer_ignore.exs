# Confirmed false positives:
#
# :callback_info_missing — Mix.Task behaviour is not included in the Dialyzer PLT,
#   so Dialyzer cannot verify the @impl Mix.Task callback contract.
#
# :unknown_function — Mix.shell/0, Mix.raise/1, Mix.Task.run/1 are not in the PLT
#   for the same reason.
#
# :no_return — Process.sleep(:infinity) in eclipse.start is intentional (blocks
#   forever to keep the VM alive). Dialyzer correctly identifies this as no-return,
#   but it is the desired behavior for a long-running proxy task.
#
# :call — Dialyzer flags the Node.start/2 success branch in OTP 27+ because the
#   updated spec makes the {:ok, pid} path look unreachable from the call site.
#   The code handles all three return branches correctly at runtime.
#
# :call_without_opaque (REMOVED Phase 6 Plan 06): the 5.2-era client TCP path
#   used `Eclipse.Segment.line(data, data, :client)` then threaded the
#   MapSet-flagged struct into Chain.run/2, surfacing the MapSet opacity
#   false-positive. Plan 06 Task 1 replaces that path with LineBuffer-driven
#   segment emission (LineBuffer's emitter populates flags via
#   `Eclipse.Segment.line/3` whose @dialyzer {:no_contracts} suppresses at
#   the source) so the call-site suppression here is no longer needed.
#
# :call (lib/eclipse/plugins/ping.ex, lib/eclipse/plugins/uat_phase_6.ex):
#   The macro-emitted `Eclipse.Triggers.register_chain(%Eclipse.Chain{...})`
#   call constructs a Chain whose `:steps` are maps with `:context` and `:kind`
#   fields — fields that the macro pipeline uses internally and that are
#   absent from the public `Eclipse.Chain.step` type spec (which lists only
#   `:source`, `:pattern`, `:modifiers`). Elixir maps tolerate the extra
#   fields at runtime (proven by 359/0 tests including chain_dispatcher_test
#   end-to-end), but Dialyzer flags the type-spec mismatch as a contract
#   violation. The cleanest long-term fix is to widen the step type spec to
#   include `:context` and `:kind`, but that's a `lib/eclipse/chain.ex` edit
#   that's out of Plan 07's scope. Phase 6.x cleanup (todos/2026-05-01) will
#   absorb it. Same ignore needed for any built-in plugin that uses the
#   declarative `match`/`then`/`then_maybe` decorators.
#
# :call_without_opaque (lib/eclipse/plugins/ping.ex):
#   Eclipse.Plugins.Ping calls `Eclipse.ConnectionHandler.inject(conn_pid, pong)`
#   where `pong` is built by `Eclipse.Segment.gmcp/3`. The gmcp/3 constructor's
#   return type carries `flags: MapSet.t(atom())` which Dialyzer treats as
#   opaque relative to the inject/2 spec. `Segment.gmcp/3` already has
#   `@dialyzer {:no_contracts, gmcp: 3}` to suppress at the source, but the
#   suppression doesn't propagate through the call site to inject/2. Same
#   false positive that was on connection_handler.ex pre-Plan-06; safer to
#   ignore at the call site than to widen `Segment.t()` away from MapSet.
[
  {"lib/mix/tasks/eclipse/connect.ex", :callback_info_missing},
  {"lib/mix/tasks/eclipse/connect.ex", :unknown_function},
  {"lib/mix/tasks/eclipse/start.ex", :callback_info_missing},
  {"lib/mix/tasks/eclipse/start.ex", :no_return},
  {"lib/mix/tasks/eclipse/start.ex", :call},
  {"lib/mix/tasks/eclipse/start.ex", :unknown_function},
  {"lib/eclipse/plugins/ping.ex", :call},
  {"lib/eclipse/plugins/ping.ex", :call_without_opaque},
  {"lib/eclipse/plugins/uat_phase_6.ex", :call}
]
