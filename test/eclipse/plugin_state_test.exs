defmodule Eclipse.PluginStateTest do
  use ExUnit.Case, async: true

  @moduletag :unit
  @moduletag :per04

  alias Eclipse.TestPlugin.{A, WithConfig}

  describe "Config preservation on reconnect" do
    test "default handle_connected/2 resets :runtime, preserves :config" do
      state = %{
        __eclipse__: %{name: :test_plugin_with_config, deps: [], opts: []},
        config: %{mount: :horse, hp_threshold: 80},
        runtime: %{active: true, target: "some_enemy"}
      }

      {:ok, new_state} = WithConfig.handle_connected(self(), state)
      assert new_state.config == %{mount: :horse, hp_threshold: 80}
      assert new_state.runtime == %{active: false}
    end

    test "default handle_connected/2 falls back to full reset for plugins without :config key" do
      {:ok, state} = A.eclipse_init([])
      refute Map.has_key?(state, :config)
      {:ok, new_state} = A.handle_connected(self(), state)
      refute Map.has_key?(new_state, :config)
    end
  end
end
