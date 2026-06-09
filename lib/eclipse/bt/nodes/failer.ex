defmodule Eclipse.BT.Failer do
  @moduledoc """
  Always returns :failed regardless of its child's result.

  Ticks the child and discards its status, returning :failed with the
  (potentially modified) controller. The child still executes and can mutate
  the controller — only the status is overridden.

  Use this to wrap a node that should always cause its parent Sequence to abort,
  regardless of the node's own outcome.
  """

  defstruct child: nil

  @type t :: %__MODULE__{child: term()}
end
