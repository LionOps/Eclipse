defmodule Eclipse.PluginTest do
  use ExUnit.Case, async: true

  alias Eclipse.TestPlugin.{A, B, Crasher, StateRetainer, WithState}

  @moduletag :unit
  @moduletag :plg11

  describe "behaviour contract" do
    test "Eclipse.Plugin defines all required callbacks" do
      callbacks = Eclipse.Plugin.behaviour_info(:callbacks)
      assert {:eclipse_init, 1} in callbacks
      assert {:start_link, 1} in callbacks
    end

    test "Eclipse.Plugin defines all optional callbacks" do
      optional = Eclipse.Plugin.behaviour_info(:optional_callbacks)
      assert {:handle_server_line, 2} in optional
      assert {:handle_client_command, 2} in optional
      assert {:handle_gmcp, 3} in optional
      assert {:handle_event, 2} in optional
      assert {:handle_connected, 2} in optional
      assert {:handle_disconnected, 1} in optional
    end

    test "required callbacks are not optional" do
      optional = Eclipse.Plugin.behaviour_info(:optional_callbacks)
      refute {:eclipse_init, 1} in optional
      refute {:start_link, 1} in optional
    end
  end

  describe "macro injection" do
    test "use Eclipse.Plugin compiles a module with @behaviour Eclipse.Plugin" do
      assert A.__info__(:attributes)
             |> Keyword.get_values(:behaviour)
             |> List.flatten()
             |> Enum.member?(Eclipse.Plugin)
    end

    test "compiled plugin module has start_link/1 function" do
      assert function_exported?(A, :start_link, 1)
    end

    test "compiled plugin module has GenServer behavior" do
      assert A.__info__(:attributes)
             |> Keyword.get_values(:behaviour)
             |> List.flatten()
             |> Enum.member?(GenServer)
    end

    test "eclipse_init/1 returns state with __eclipse__ metadata — plugin A" do
      assert {:ok, %{__eclipse__: %{name: :test_plugin_a, deps: []}}} =
               A.eclipse_init([])
    end

    test "eclipse_init/1 returns state with __eclipse__ metadata — plugin B (with deps)" do
      assert {:ok, %{__eclipse__: %{name: :test_plugin_b, deps: [A]}}} =
               B.eclipse_init([])
    end
  end

  describe "default callbacks" do
    setup do
      {:ok, state} = A.eclipse_init([])
      %{state: state}
    end

    test "default handle_server_line/2 returns {:ok, state} unchanged", %{state: state} do
      assert {:ok, ^state} = A.handle_server_line("some line", state)
    end

    test "default handle_client_command/2 returns {:ok, state} unchanged", %{state: state} do
      assert {:ok, ^state} = A.handle_client_command("go north", state)
    end

    test "default handle_gmcp/3 returns {:ok, state} unchanged", %{state: state} do
      assert {:ok, ^state} =
               A.handle_gmcp("Char.Vitals", %{hp: 100}, state)
    end

    test "default handle_event/2 returns {:ok, state} unchanged", %{state: state} do
      assert {:ok, ^state} = A.handle_event(:some_event, state)
    end

    test "default handle_disconnected/1 returns {:ok, state} unchanged", %{state: state} do
      assert {:ok, ^state} = A.handle_disconnected(state)
    end
  end

  describe "handle_connected default — D-05 state reset" do
    test "default handle_connected/2 resets state to fresh eclipse_init result" do
      dirty_state = %{__eclipse__: %{name: :test_plugin_a, deps: [], opts: []}, dirty: true}
      {:ok, fresh_state} = A.handle_connected(self(), dirty_state)
      {:ok, expected} = A.eclipse_init([])
      expected = Map.update!(expected, :__eclipse__, &Map.put(&1, :opts, []))
      assert fresh_state == expected
    end

    test "WithState plugin default handle_connected resets to its eclipse_init state" do
      dirty = %{__eclipse__: %{name: :test_plugin_with_state, deps: [], opts: []}, counter: 99}
      {:ok, fresh} = WithState.handle_connected(self(), dirty)
      {:ok, expected} = WithState.eclipse_init([])
      expected = Map.update!(expected, :__eclipse__, &Map.put(&1, :opts, []))
      assert fresh == expected
    end
  end

  describe "defoverridable — plugin can override callbacks" do
    test "StateRetainer overrides handle_connected to retain state" do
      original_state = %{
        __eclipse__: %{name: :test_plugin_state_retainer, deps: []},
        retained: "original"
      }

      {:ok, returned_state} =
        StateRetainer.handle_connected(self(), original_state)

      # StateRetainer retains state instead of resetting
      assert returned_state == original_state
    end
  end

  describe "Crasher fixture" do
    test "TestPlugin.Crasher.handle_cast(:crash, state) raises" do
      {:ok, state} = Crasher.eclipse_init([])

      assert_raise RuntimeError, "deliberate crash", fn ->
        Crasher.handle_cast(:crash, state)
      end
    end
  end
end
