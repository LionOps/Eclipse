defmodule Eclipse.EventRegistry do
  @moduledoc """
  Dedicated Registry for Eclipse.Events pub/sub subscriptions.

  Kept separate from Eclipse.PluginRegistry so that event subscribers
  (including framework processes like Eclipse.BT.Loop) do not appear in
  the plugin process registry. PluginRegistry holds plugin process pids;
  EventRegistry holds event subscriber pids. Mixing them would cause test
  cleanup logic that iterates PluginRegistry to kill non-plugin framework
  processes.

  This is a supervised, duplicate-key Registry. It is started in
  Eclipse.Application.build_children/2 alongside PluginRegistry.
  """

  def child_spec(opts) do
    Registry.child_spec(
      keys: :duplicate,
      name: __MODULE__,
      partitions: System.schedulers_online()
    )
    |> Map.merge(Keyword.get(opts, :overrides, %{}))
  end
end
