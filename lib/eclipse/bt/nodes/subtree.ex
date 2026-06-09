defmodule Eclipse.BT.SubTree do
  @moduledoc """
  Delegates to a lazily-evaluated subtree returned by a 0-arity function.

  The engine calls `func.()` to obtain the root node, then ticks it normally.
  This defers tree construction until tick time, enabling dynamic or recursive
  subtrees that would cause cycles if embedded statically.

  The `func` field holds a 0-arity function reference: `fn -> oc_selector([...]) end`.
  Use `oc_subtree/1` from `Eclipse.BT.Route` to build this struct in route DSL.
  """

  defstruct func: nil

  @type t :: %__MODULE__{func: (-> term()) | nil}
end
