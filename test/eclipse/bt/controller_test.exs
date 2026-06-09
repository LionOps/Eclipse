defmodule Eclipse.BT.ControllerTest do
  use ExUnit.Case, async: true

  # CMB-05: Eclipse.BT.Controller struct.

  describe "fresh %Eclipse.BT.Controller{} has plan: [], hints: %{}, tags: empty MapSet" do
    test "plan defaults to []" do
      assert %Eclipse.BT.Controller{}.plan == []
    end

    test "hints defaults to empty map" do
      assert %Eclipse.BT.Controller{}.hints == %{}
    end

    test "tags defaults to empty MapSet" do
      assert %Eclipse.BT.Controller{}.tags == MapSet.new()
    end

    test "tags field is a MapSet" do
      assert MapSet.equal?(%Eclipse.BT.Controller{}.tags, MapSet.new())
    end
  end

  describe "plan is the field cleared per tick" do
    test "plan can be reset to [] while other fields are preserved" do
      ctrl = %Eclipse.BT.Controller{
        plan: [{:default, ["attack"]}],
        hints: %{priority: 1},
        tags: MapSet.new([:aggro])
      }

      cleared = %{ctrl | plan: []}
      assert cleared.plan == []
      assert cleared.hints == %{priority: 1}
      assert MapSet.member?(cleared.tags, :aggro)
    end

    test "plan accumulates tuples of {queue_type, commands}" do
      ctrl = %Eclipse.BT.Controller{}
      updated = %{ctrl | plan: [{:default, ["punch", "kick"]}]}
      assert updated.plan == [{:default, ["punch", "kick"]}]
    end
  end
end
