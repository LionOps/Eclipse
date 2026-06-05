# Confirmed false positives — each surviving entry carries present-tense `Why kept:`
# rationale per 06.4-SUMMARY.md §Stale code sweep dispositions.
#
# Why kept (`:callback_info_missing`, mix tasks):
#   Mix.Task behaviour is not included in the Dialyzer PLT, so Dialyzer cannot
#   verify the `@impl Mix.Task` callback contract. Permanent PLT-coverage
#   limitation; not a back-compat artifact.
#
# Why kept (`:unknown_function`, mix tasks):
#   Mix.shell/0, Mix.raise/1, and Mix.Task.run/1 are not in the PLT for the same
#   reason. Same PLT-coverage limitation.
#
# Why kept (`:no_return`, eclipse.start):
#   Process.sleep(:infinity) in `eclipse.start` is intentional (blocks forever
#   to keep the VM alive). Dialyzer correctly identifies this as no-return; the
#   no-return shape is the desired behavior for the long-running proxy task.
#
# Why kept (`:call`, eclipse.start):
#   Dialyzer flags the Node.start/2 success branch in OTP 27+ because the
#   updated spec makes the `{:ok, pid}` path look unreachable from the call
#   site. The code handles all three return branches correctly at runtime.
#
# Why kept (`:call`, declarative-decorator plugins — ping.ex, command_queue.ex, uat/chain_controls.ex, uat/phase_6.ex):
#   The macro-emitted `Eclipse.Triggers.register_chain(%Eclipse.Chain{...})` call
#   constructs a Chain whose `:steps` are maps with `:context` and `:kind`
#   fields — fields that the macro pipeline uses internally and that are absent
#   from the public `Eclipse.Chain.step` type spec (which lists only `:source`,
#   `:pattern`, `:modifiers`). Elixir maps tolerate the extra fields at runtime
#   (proven by the full test suite), but Dialyzer flags the type-spec mismatch
#   as a contract violation. The cleanest long-term fix is to widen the step
#   type spec in `lib/eclipse/chain.ex` to include `:context` and `:kind`; that
#   widening requires a Chain consolidation pass to land cleanly and is deferred.
#   Same suppression is needed for every built-in plugin that uses the declarative
#   `oc_match` / `oc_then` / `oc_then_maybe` decorator surface.
#
# Why kept (`:call_without_opaque`, ping.ex, command_queue.ex):
#   These plugins call `Eclipse.ConnectionHandler.inject(conn_pid, segment)`
#   where `segment` is built by `Eclipse.Segment.line/3` or `Eclipse.Segment.gmcp/3`.
#   The constructors' return types carry `flags: MapSet.t(atom())` which Dialyzer
#   treats as opaque relative to the inject/2 spec. The segment constructors already
#   carry `@dialyzer {:no_contracts, ...}` to suppress at the source, but the
#   suppression does not propagate through the call site to inject/2. Safer to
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
  {"lib/eclipse/plugins/command_queue.ex", :call},
  {"lib/eclipse/plugins/command_queue.ex", :call_without_opaque},
  {"lib/eclipse/plugins/uat/chain_controls.ex", :call},
  {"lib/eclipse/plugins/uat/phase_6.ex", :call}
]
