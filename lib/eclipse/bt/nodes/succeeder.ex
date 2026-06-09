defmodule Eclipse.BT.Succeeder do
  @moduledoc """
  Always returns :complete regardless of its child's result.

  Ticks the child and discards its status, returning :complete with the
  (potentially modified) controller. The child still executes and can mutate
  the controller — only the status is overridden.

  Use this to wrap an action that must never block a sequence even if it fails.
  """

  defstruct child: nil

  @type t :: %__MODULE__{child: term()}
end
