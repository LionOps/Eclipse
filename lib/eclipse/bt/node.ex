defmodule Eclipse.BT.Node do
  @moduledoc """
  Contract for behavior tree leaf nodes (predicates and actions).

  Both predicates and actions implement the same callback: predicates return the
  controller unchanged, while actions append command batches to controller.plan.

  Implement this behaviour for each leaf node type. The engine dispatches leaf atoms
  via `node_module.call(model, controller)` — the module atom IS the node reference.
  No registration required.
  """

  @callback call(model :: Eclipse.BT.Model.t(), controller :: Eclipse.BT.Controller.t()) ::
              {:complete | :failed, Eclipse.BT.Controller.t()}
end
