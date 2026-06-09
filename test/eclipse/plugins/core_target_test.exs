defmodule Eclipse.Plugins.CoreTargetTest do
  @moduledoc """
  Test suite for Eclipse.Plugins.Core.Target.

  Covers the ETS-backed target tracking plugin: module exports, StateProvider
  behaviour, ETS initialization, set/get roundtrip, and GMCP trigger_match
  dispatch.

  Uses async: false because the plugin creates a named ETS table
  (:eclipse_core_target) and registers with Eclipse.BT.Loop — both of which are
  global state. The named Loop is expected to be running (started by Application).
  """

  use ExUnit.Case, async: false

  alias Eclipse.Plugins.Core.Target

  @moduletag :unit

  # Start one supervised plugin process per test; clean up the ETS table between
  # tests so each test gets a fresh table from init.
  setup do
    # Drop leftover ETS table from a previous test (if any).
    case :ets.whereis(:eclipse_core_target) do
      :undefined -> :ok
      _tid -> :ets.delete(:eclipse_core_target)
    end

    {:ok, pid} = start_supervised({Target, []})

    %{pid: pid}
  end

  # ---------------------------------------------------------------------------
  # Module / export surface
  # ---------------------------------------------------------------------------

  describe "module existence and exports" do
    test "Eclipse.Plugins.Core.Target module exists and is loadable" do
      assert Code.ensure_loaded?(Target)
    end

    test "set_target/1 is exported" do
      assert function_exported?(Target, :set_target, 1)
    end

    test "get_target/0 is exported" do
      assert function_exported?(Target, :get_target, 0)
    end

    test "domain/0 is exported" do
      assert function_exported?(Target, :domain, 0)
    end

    test "build/1 is exported" do
      assert function_exported?(Target, :build, 1)
    end
  end

  # ---------------------------------------------------------------------------
  # StateProvider behaviour
  # ---------------------------------------------------------------------------

  describe "StateProvider behaviour" do
    test "domain/0 returns :target" do
      assert Target.domain() == :target
    end

    test "build/1 returns nil on a fresh start" do
      assert Target.build(self()) == nil
    end
  end

  # ---------------------------------------------------------------------------
  # ETS table created on init
  # ---------------------------------------------------------------------------

  describe "ETS table lifecycle" do
    test "after start, :eclipse_core_target ETS table exists" do
      assert :ets.whereis(:eclipse_core_target) != :undefined
    end

    test "initial {:target, nil} row exists after start" do
      assert :ets.lookup(:eclipse_core_target, :target) == [{:target, nil}]
    end
  end

  # ---------------------------------------------------------------------------
  # set_target / get_target roundtrip
  # ---------------------------------------------------------------------------

  describe "set_target/get_target roundtrip" do
    test "cast {:set_target, val} + flush → get_target/0 returns set value", %{pid: pid} do
      GenServer.cast(pid, {:set_target, "Whirran"})
      :sys.get_state(pid)

      assert Target.get_target() == "Whirran"
    end

    test "build/1 returns the set value after cast", %{pid: pid} do
      GenServer.cast(pid, {:set_target, "Whirran"})
      :sys.get_state(pid)

      assert Target.build(self()) == "Whirran"
    end

    test "cast {:set_target, nil} resets to nil", %{pid: pid} do
      GenServer.cast(pid, {:set_target, "Whirran"})
      :sys.get_state(pid)
      assert Target.get_target() == "Whirran"

      GenServer.cast(pid, {:set_target, nil})
      :sys.get_state(pid)
      assert Target.get_target() == nil
    end
  end

  # ---------------------------------------------------------------------------
  # GMCP trigger_match updates ETS
  # ---------------------------------------------------------------------------

  describe "GMCP trigger_match dispatch" do
    test "trigger_match :bt_set_target updates ETS from seg.body", %{pid: pid} do
      seg = %Eclipse.Segment{
        source: :client,
        type: :gmcp,
        header: "Eclipse.BT.SetTarget",
        body: %{"target" => "Rijetta"}
      }

      send(pid, {:trigger_match, :bt_set_target, %{}, seg, self()})
      :sys.get_state(pid)

      assert Target.get_target() == "Rijetta"
    end

    test "GMCP target value is stored as binary (atom-table safety)", %{pid: pid} do
      seg = %Eclipse.Segment{
        source: :client,
        type: :gmcp,
        header: "Eclipse.BT.SetTarget",
        body: %{"target" => "Rijetta"}
      }

      send(pid, {:trigger_match, :bt_set_target, %{}, seg, self()})
      :sys.get_state(pid)

      assert is_binary(Target.get_target())
    end
  end
end
