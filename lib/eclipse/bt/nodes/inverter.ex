defmodule Eclipse.BT.Inverter do
  @moduledoc """
  Inverts the result of its single child node.

  Returns :complete when the child returns :failed, and :failed when the child
  returns :complete. The controller is passed through unchanged in both cases.

  Use this as a NOT decorator: wrap a predicate to express its negation.
  """

  defstruct child: nil

  @type t :: %__MODULE__{child: term()}
end
