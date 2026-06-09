defmodule Eclipse.BT.Model do
  @moduledoc """
  Domain-keyed aggregate of all StateProvider contributions. Assembled by
  Eclipse.BT.Loop before each tick via Map.put/3 for each registered domain.

  Predicates access domains via `Map.get(model, :domain_key)` — returns nil for
  absent domains (StateProvider not running). Do not access via `model.domain_key`
  directly unless the predicate guarantees the provider is always running.

  ## Struct shape

  The struct is defined as `defstruct []` with domains populated via `Map.put/3`.
  This preserves `model.balance.eq` / `model.combat.affs` dot-access syntax after
  population. Predicates read possibly-absent domains via `Map.get(model, :domain)`,
  which returns nil rather than raising — safe when a StateProvider is not running.
  """

  defstruct []

  @type t :: %__MODULE__{}
end
