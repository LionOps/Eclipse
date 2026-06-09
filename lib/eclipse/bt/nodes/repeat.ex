defmodule Eclipse.BT.Repeat do
  @moduledoc """
  Runs its child exactly `count` times, stopping early on :failed.

  Returns :complete if the child succeeds on all `count` iterations. Returns
  :failed as soon as the child returns :failed (does not continue remaining
  iterations). The controller accumulates mutations across all completed iterations.

  The `count` field is a positive integer specifying the exact number of repetitions.
  It may be a runtime value — `oc_repeat/2` accepts any expression for the count.

  Warning: unbounded loop risk does not apply to Repeat (count is finite), but a
  very large count combined with slow leaf nodes can still stall the engine. Keep
  counts reasonable. The engine enforces an `@max_iterations` cap across all looping
  nodes — if exceeded, `Eclipse.BT.Engine` returns :failed for the enclosing node.
  """

  defstruct child: nil, count: 1

  @type t :: %__MODULE__{child: term(), count: pos_integer()}
end
