# All six entries are confirmed false positives in dev-only Mix task modules:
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
[
  {"lib/mix/tasks/eclipse/connect.ex", :callback_info_missing},
  {"lib/mix/tasks/eclipse/connect.ex", :unknown_function},
  {"lib/mix/tasks/eclipse/start.ex", :callback_info_missing},
  {"lib/mix/tasks/eclipse/start.ex", :no_return},
  {"lib/mix/tasks/eclipse/start.ex", :call},
  {"lib/mix/tasks/eclipse/start.ex", :unknown_function}
]
