defmodule Eclipse.PluginRegistry do
  @moduledoc """
  Named Registry for Eclipse plugin process lookup.

  Keys: plugin module atoms. Values: module atom (for dispatch).
  `:duplicate` — allows crash-restart without registration race (RESEARCH.md Pitfall 2).
  `:read_concurrency` — Phase 5/7 consumers read from any process.

  ## Registry dual-pattern

  This single Registry serves two distinct purposes:

  1. **Named process lookup** — `{:via, Registry, {Eclipse.PluginRegistry, __MODULE__}}` as
     the GenServer name in `start_link/1`. This is how individual plugin PIDs are resolved
     by module atom: `Registry.lookup(Eclipse.PluginRegistry, MyPlugin)` → `[{pid, _}]`.

  2. **Broadcast dispatch** — `Registry.select/2` with a match-all spec (or iterating
     `Registry.lookup/2` per module) to enumerate all registered plugins for connection
     lifecycle notifications. Because keys are `:duplicate`, all registered entries are
     visible regardless of key value.

  These two patterns coexist in the same table without conflict. Phase 5 uses pattern 1
  for targeted per-plugin dispatch; Phase 7 uses pattern 2 for PubSub broadcasting.
  """

  def child_spec(_opts) do
    {Registry, keys: :duplicate, name: __MODULE__, read_concurrency: true}
  end
end
