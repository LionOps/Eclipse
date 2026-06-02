defmodule Eclipse.PluginRegistry do
  @moduledoc """
  Named Registry for Eclipse plugin process lookup.

  Keys: plugin module atoms. Values: module atom (for dispatch).
  `:duplicate` — allows crash-restart without registration race.
  `:read_concurrency` — consumers read from any process.

  ## Registry tri-pattern

  This single Registry serves three distinct purposes:

  1. **Named process lookup** — `{:via, Registry, {Eclipse.PluginRegistry, __MODULE__}}` as
     the GenServer name in `start_link/1`. This is how individual plugin PIDs are resolved
     by module atom: `Registry.lookup(Eclipse.PluginRegistry, MyPlugin)` → `[{pid, _}]`.

  2. **Internal broadcast dispatch** — `Registry.dispatch/3` on the well-known atom
     `:middleware_chain_changed` (and any other framework-internal keys). Subscribers
     are `Eclipse.ConnectionHandler` processes that registered at init/1 to refresh
     cached middleware chains. Because keys are `:duplicate`, multiple subscribers per
     key coexist without conflict.

  3. **Plugin-author-facing topic-keyed events** — `Eclipse.Events.publish/2` and
     `Eclipse.Events.subscribe/1` use the same `Registry.dispatch/3` and
     `Registry.register/3` primitives, but on arbitrary atom topics. Subscribers
     receive `{:eclipse_event, topic, payload}` envelopes. See `Eclipse.Events` for
     the reserved `:eclipse_*` framework topics and the async fire-and-forget
     contract.

  All three patterns coexist in the same table without conflict. Pattern 1 drives
  targeted per-plugin dispatch; patterns 2 and 3 drive PubSub broadcasting (the
  third over plugin-author-facing topics).
  """

  def child_spec(_opts) do
    {Registry, keys: :duplicate, name: __MODULE__, read_concurrency: true}
  end
end
