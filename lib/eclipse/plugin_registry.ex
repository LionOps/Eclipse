defmodule Eclipse.PluginRegistry do
  @moduledoc """
  Named Registry for Eclipse plugin process lookup.

  Keys: plugin module atoms. Values: module atom (for dispatch).
  `:duplicate` — allows crash-restart without registration race.
  `:read_concurrency` — consumers read from any process.

  ## Registry dual-pattern

  This single Registry serves two distinct purposes:

  1. **Named process lookup** — `{:via, Registry, {Eclipse.PluginRegistry, __MODULE__}}` as
     the GenServer name in `start_link/1`. This is how individual plugin PIDs are resolved
     by module atom: `Registry.lookup(Eclipse.PluginRegistry, MyPlugin)` → `[{pid, _}]`.

  2. **Broadcast dispatch** — `Registry.select/2` with a match-all spec (or iterating
     `Registry.lookup/2` per module) to enumerate all registered plugins for connection
     lifecycle notifications. Because keys are `:duplicate`, all registered entries are
     visible regardless of key value.

  These two patterns coexist in the same table without conflict. Pattern 1
  drives targeted per-plugin dispatch; pattern 2 drives PubSub broadcasting.
  """

  def child_spec(_opts) do
    {Registry, keys: :duplicate, name: __MODULE__, read_concurrency: true}
  end
end
