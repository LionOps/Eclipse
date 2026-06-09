defmodule Eclipse.BT.UntilSuccess do
  @moduledoc """
  Repeats its child until the child returns :complete, then returns :complete.

  Ticks the child on each iteration. If the child returns :failed, the loop
  continues immediately (in the same tick). If the child returns :complete,
  the loop stops and UntilSuccess returns :complete.

  Warning: an unbounded loop over a child that never changes state will spin the
  engine indefinitely within a single tick. This is the primary misuse risk.
  `Eclipse.BT.Engine` enforces an `@max_iterations` cap — if the child fails
  that many times without succeeding, the engine returns :failed for this node.
  Design leaf predicates so they can change state across conditions. Do not use
  UntilSuccess over a pure predicate that reads static model data.
  """

  defstruct child: nil

  @type t :: %__MODULE__{child: term()}
end
