defmodule Eclipse.BT.Controller do
  @moduledoc """
  Mutable state bag for behavior tree execution.

  Carried through the tick and returned by the engine. The Loop resets `plan` to `[]`
  before each tick; all other fields persist across ticks.

  ## Fields

  - `plan`   — `[{queue_type, [command]}]` — command batches queued during the tick.
               Always cleared to `[]` before ticking so actions accumulate
               fresh per-prompt.
  - `hints`  — `%{atom => any}` — arbitrary per-tick coordination map. Persists across
               ticks unless a node explicitly clears an entry.
  - `tags`   — `MapSet` of atoms — general-purpose tag set for route-level state.
               Persists across ticks.
  """

  defstruct plan: [],
            hints: %{},
            tags: MapSet.new()

  @type t :: %__MODULE__{
          plan: [{atom(), [binary()]}],
          hints: %{(atom() | binary()) => term()},
          tags: MapSet.t()
        }
end
