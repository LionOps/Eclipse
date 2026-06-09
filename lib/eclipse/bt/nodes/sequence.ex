defmodule Eclipse.BT.Sequence do
  @moduledoc """
  Runs children in order; returns :complete only if all children succeed.

  The engine stops evaluating remaining children as soon as one returns :failed.
  If all children return :complete, the sequence returns :complete.

  An empty children list returns :complete immediately.

  This is the AND-node of the behavior tree. Use it to express ordered prerequisites:
  all steps must succeed in order for the sequence to succeed.
  """

  defstruct children: []

  @type t :: %__MODULE__{children: [term()]}
end
