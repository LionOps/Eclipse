defmodule Eclipse.BT.Executor do
  @moduledoc """
  Runs all children unconditionally; returns :complete if any child succeeds.

  Unlike a Selector, the Executor does NOT stop on first success — it ticks
  every child regardless of individual outcomes. The controller accumulates
  mutations from all children, including those that fail. Returns :complete if
  at least one child returned :complete; returns :failed if all children failed.

  An empty children list returns :failed immediately.

  Use this to express parallel side-effecting actions: queue multiple commands
  from independent action nodes in a single tick, even if some conditions fail.

  Note: controller mutations from failing children ARE applied — child ordering
  can affect the final controller state when children modify shared fields.
  """

  defstruct children: []

  @type t :: %__MODULE__{children: [term()]}
end
