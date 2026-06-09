defmodule Eclipse.BT.Selector do
  @moduledoc """
  Tries children in order; returns :complete on the first child that succeeds.

  The engine stops evaluating remaining children as soon as one returns :complete.
  If all children return :failed, the selector returns :failed.

  An empty children list returns :failed immediately.

  This is the OR-node of the behavior tree. Use it to express fallback logic:
  try the preferred action first; fall back to alternatives on failure.
  """

  defstruct children: []

  @type t :: %__MODULE__{children: [term()]}
end
