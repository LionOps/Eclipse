defmodule Eclipse.BT.NodeTest do
  use ExUnit.Case, async: true

  # CMB-04: Eclipse.BT.Node behaviour — one callback call/2.
  # Fixture modules defined in-test to prove behaviour dispatch without
  # external dependencies (isolated unit test).

  defmodule FixturePredicate do
    @moduledoc false
    @behaviour Eclipse.BT.Node

    @impl Eclipse.BT.Node
    def call(_model, controller), do: {:complete, controller}
  end

  defmodule FixtureAction do
    @moduledoc false
    @behaviour Eclipse.BT.Node

    @impl Eclipse.BT.Node
    def call(_model, controller) do
      updated = %{controller | plan: controller.plan ++ [{:default, ["attack"]}]}
      {:complete, updated}
    end
  end

  defmodule FixtureFailingNode do
    @moduledoc false
    @behaviour Eclipse.BT.Node

    @impl Eclipse.BT.Node
    def call(_model, controller), do: {:failed, controller}
  end

  describe "module implementing Eclipse.BT.Node call/2 is dispatched by the engine" do
    test "call/2 dispatches correctly via the behaviour" do
      model = %Eclipse.BT.Model{}
      controller = %Eclipse.BT.Controller{}
      assert {result, _ctrl} = FixturePredicate.call(model, controller)
      assert result in [:complete, :failed]
    end

    test "behaviour-implementing module is recognized via behaviours/1" do
      assert Eclipse.BT.Node in (FixturePredicate.__info__(:attributes)[:behaviour] || [])
    end
  end

  describe "predicate returns controller unchanged" do
    test "predicate returns {:complete, controller} with same controller fields" do
      model = %Eclipse.BT.Model{}
      controller = %Eclipse.BT.Controller{hints: %{name: :enemy}}
      assert {:complete, returned_ctrl} = FixturePredicate.call(model, controller)
      assert returned_ctrl.hints == %{name: :enemy}
      assert returned_ctrl.plan == []
    end
  end

  describe "action mutates controller.plan" do
    test "action appends to controller.plan" do
      model = %Eclipse.BT.Model{}
      controller = %Eclipse.BT.Controller{}
      assert {:complete, updated} = FixtureAction.call(model, controller)
      assert updated.plan == [{:default, ["attack"]}]
    end

    test "failing node returns :failed with controller" do
      model = %Eclipse.BT.Model{}
      controller = %Eclipse.BT.Controller{}
      assert {:failed, returned} = FixtureFailingNode.call(model, controller)
      assert returned == controller
    end
  end
end
