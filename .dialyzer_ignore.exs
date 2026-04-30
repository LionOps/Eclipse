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
# :call_without_opaque on connection_handler.ex — same MapSet-opacity false
#   positive documented at lib/eclipse/segment.ex:54-61. The Eclipse.Segment.t()
#   type declares flags: MapSet.t(atom()) (opaque internals), but MapSet.new()'s
#   inferred success typing is the concrete %MapSet{map: %{}}. The constructors
#   in Segment use @dialyzer {:no_contracts} to suppress at the source, but
#   call sites that thread the resulting struct into another typed function
#   (Chain.run/2 here) re-surface the same opacity mismatch. Suppress at the
#   call site too — same root cause, no runtime safety lost.
[
  {"lib/mix/tasks/eclipse/connect.ex", :callback_info_missing},
  {"lib/mix/tasks/eclipse/connect.ex", :unknown_function},
  {"lib/mix/tasks/eclipse/start.ex", :callback_info_missing},
  {"lib/mix/tasks/eclipse/start.ex", :no_return},
  {"lib/mix/tasks/eclipse/start.ex", :call},
  {"lib/mix/tasks/eclipse/start.ex", :unknown_function},
  {"lib/eclipse/connection_handler.ex", :call_without_opaque}
]
