defmodule Eclipse.BT.EngineTest do
  use ExUnit.Case, async: true

  # CMB-03: Engine.tick/3 dispatches over all BT node types.
  # Leaf fixture modules defined at module level so they are compiled into the test module.

  alias Eclipse.BT.Controller
  alias Eclipse.BT.Engine
  alias Eclipse.BT.Model

  alias Eclipse.BT.{
    Executor,
    Failer,
    Inverter,
    Repeat,
    Selector,
    Sequence,
    SubTree,
    Succeeder,
    UntilFail,
    UntilSuccess
  }

  # ---------------------------------------------------------------------------
  # Fixture leaf nodes used across tests
  # ---------------------------------------------------------------------------

  defmodule AlwaysComplete do
    @behaviour Eclipse.BT.Node
    def call(_model, controller), do: {:complete, controller}
  end

  defmodule AlwaysFail do
    @behaviour Eclipse.BT.Node
    def call(_model, controller), do: {:failed, controller}
  end

  # Appends :action to controller.plan so we can verify controller threading.
  defmodule AppendAction do
    @behaviour Eclipse.BT.Node
    def call(_model, controller) do
      {:complete, %{controller | plan: controller.plan ++ [{:main, ["attack"]}]}}
    end
  end

  # Fails on first call, succeeds on second (uses hints counter).
  defmodule FailThenComplete do
    @behaviour Eclipse.BT.Node
    def call(_model, controller) do
      count = Map.get(controller.hints, :fail_then_complete_count, 0)

      updated = %{
        controller
        | hints: Map.put(controller.hints, :fail_then_complete_count, count + 1)
      }

      if count == 0, do: {:failed, updated}, else: {:complete, updated}
    end
  end

  # Raises on call — used to test try/rescue isolation.
  defmodule RaisingLeaf do
    @behaviour Eclipse.BT.Node
    def call(_model, _controller), do: raise("intentional test error")
  end

  defp new_model, do: %Model{}
  defp new_ctrl, do: %Controller{}

  # ---------------------------------------------------------------------------
  # Selector
  # ---------------------------------------------------------------------------

  describe "Selector returns :complete on first success" do
    test "stops on first :complete child" do
      # AlwaysFail first, then AlwaysComplete — selector should return :complete
      tree = %Selector{children: [AlwaysFail, AlwaysComplete]}
      assert {:complete, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test "returns :complete even with failures before it" do
      tree = %Selector{children: [AlwaysFail, AlwaysFail, AlwaysComplete]}
      assert {:complete, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test "returns :failed when all children fail" do
      tree = %Selector{children: [AlwaysFail, AlwaysFail]}
      assert {:failed, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test "short-circuits — does not tick children after first :complete" do
      # AlwaysComplete is first; AppendAction is second — if short-circuit works,
      # plan should be empty (AppendAction never called)
      tree = %Selector{children: [AlwaysComplete, AppendAction]}
      {status, ctrl} = Engine.tick(tree, new_model(), new_ctrl())
      assert status == :complete
      assert ctrl.plan == []
    end
  end

  describe "empty Selector returns :failed" do
    test "empty children list" do
      tree = %Selector{children: []}
      c = new_ctrl()
      assert {:failed, ^c} = Engine.tick(tree, new_model(), c)
    end
  end

  # ---------------------------------------------------------------------------
  # Sequence
  # ---------------------------------------------------------------------------

  describe "Sequence fails fast on first failure" do
    test "first :failed child halts sequence" do
      tree = %Sequence{children: [AlwaysFail, AlwaysComplete]}
      assert {:failed, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test "all complete returns :complete" do
      tree = %Sequence{children: [AlwaysComplete, AlwaysComplete]}
      assert {:complete, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test "does not tick children after first failure" do
      # AppendAction is second — should not be called if AlwaysFail halts
      tree = %Sequence{children: [AlwaysFail, AppendAction]}
      {_, ctrl} = Engine.tick(tree, new_model(), new_ctrl())
      assert ctrl.plan == []
    end
  end

  describe "empty Sequence returns :complete" do
    test "empty children list" do
      tree = %Sequence{children: []}
      c = new_ctrl()
      assert {:complete, ^c} = Engine.tick(tree, new_model(), c)
    end
  end

  # ---------------------------------------------------------------------------
  # Inverter
  # ---------------------------------------------------------------------------

  describe "Inverter flips result" do
    test ":complete → :failed" do
      tree = %Inverter{child: AlwaysComplete}
      assert {:failed, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test ":failed → :complete" do
      tree = %Inverter{child: AlwaysFail}
      assert {:complete, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test "controller is preserved from child tick" do
      tree = %Inverter{child: AppendAction}
      {status, ctrl} = Engine.tick(tree, new_model(), new_ctrl())
      # AppendAction completes; Inverter flips to :failed
      assert status == :failed
      # Controller from child (AppendAction appended to plan) is preserved
      assert ctrl.plan == [{:main, ["attack"]}]
    end
  end

  # ---------------------------------------------------------------------------
  # Succeeder
  # ---------------------------------------------------------------------------

  describe "Succeeder forces :complete preserving controller" do
    test "failing child → :complete" do
      tree = %Succeeder{child: AlwaysFail}
      assert {:complete, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test "controller from child is preserved" do
      tree = %Succeeder{child: AppendAction}
      {status, ctrl} = Engine.tick(tree, new_model(), new_ctrl())
      assert status == :complete
      assert ctrl.plan == [{:main, ["attack"]}]
    end
  end

  # ---------------------------------------------------------------------------
  # Failer
  # ---------------------------------------------------------------------------

  describe "Failer forces :failed preserving controller" do
    test "completing child → :failed" do
      tree = %Failer{child: AlwaysComplete}
      assert {:failed, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test "controller from child is preserved" do
      tree = %Failer{child: AppendAction}
      {status, ctrl} = Engine.tick(tree, new_model(), new_ctrl())
      assert status == :failed
      assert ctrl.plan == [{:main, ["attack"]}]
    end
  end

  # ---------------------------------------------------------------------------
  # Executor
  # ---------------------------------------------------------------------------

  describe "Executor runs all, returns :complete if any succeed" do
    test "[AlwaysFail, AlwaysComplete] → :complete (any wins)" do
      tree = %Executor{children: [AlwaysFail, AlwaysComplete]}
      assert {:complete, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test "[AlwaysFail, AlwaysFail] → :failed" do
      tree = %Executor{children: [AlwaysFail, AlwaysFail]}
      assert {:failed, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test "runs ALL children regardless of result — controller threads through all" do
      # Two AppendAction leaves — both should run, plan should have two entries
      tree = %Executor{children: [AppendAction, AppendAction]}
      {status, ctrl} = Engine.tick(tree, new_model(), new_ctrl())
      assert status == :complete
      assert length(ctrl.plan) == 2
    end
  end

  # ---------------------------------------------------------------------------
  # Repeat
  # ---------------------------------------------------------------------------

  describe "Repeat runs N times fail-fast" do
    test "count: 3 with always-complete child returns :complete" do
      tree = %Repeat{child: AlwaysComplete, count: 3}
      assert {:complete, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test "child fails on iteration — returns :failed immediately" do
      # FailThenComplete fails on first call; Repeat with count 3 should fail on iter 1
      tree = %Repeat{child: FailThenComplete, count: 3}
      assert {:failed, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test "controller threads through all iterations on success" do
      # AppendAction appends to plan on each tick; 3 repeats → 3 plan entries
      tree = %Repeat{child: AppendAction, count: 3}
      {status, ctrl} = Engine.tick(tree, new_model(), new_ctrl())
      assert status == :complete
      assert length(ctrl.plan) == 3
    end
  end

  # ---------------------------------------------------------------------------
  # SubTree
  # ---------------------------------------------------------------------------

  describe "SubTree delegates to func.()" do
    test "func returning Selector with AlwaysComplete → :complete" do
      tree = %SubTree{func: fn -> %Selector{children: [AlwaysComplete]} end}
      assert {:complete, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test "func returning AlwaysFail leaf → :failed" do
      tree = %SubTree{func: fn -> AlwaysFail end}
      assert {:failed, _} = Engine.tick(tree, new_model(), new_ctrl())
    end
  end

  # ---------------------------------------------------------------------------
  # UntilSuccess
  # ---------------------------------------------------------------------------

  describe "UntilSuccess loops until :complete" do
    test "succeeds after first failure (FailThenComplete)" do
      # FailThenComplete fails on first call, completes on second
      tree = %UntilSuccess{child: FailThenComplete}
      assert {:complete, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test "always-completing child returns immediately" do
      tree = %UntilSuccess{child: AlwaysComplete}
      assert {:complete, _} = Engine.tick(tree, new_model(), new_ctrl())
    end
  end

  # ---------------------------------------------------------------------------
  # UntilFail
  # ---------------------------------------------------------------------------

  describe "UntilFail loops until :failed then returns :complete" do
    test "always-failing child → returns :complete immediately" do
      tree = %UntilFail{child: AlwaysFail}
      assert {:complete, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test "child that completes once then fails — loops until fail" do
      # FailThenComplete: fails on 1st call (count=0), completes on 2nd+ (count>=1)
      # UntilFail needs the child to FAIL. On first call (count=0) it fails, so
      # UntilFail returns :complete immediately.
      tree = %UntilFail{child: FailThenComplete}
      assert {:complete, _} = Engine.tick(tree, new_model(), new_ctrl())
    end
  end

  # ---------------------------------------------------------------------------
  # Gas limit (@max_iterations)
  # ---------------------------------------------------------------------------

  describe "looping node hitting @max_iterations returns :failed (gas limit)" do
    test "UntilSuccess with always-failing child terminates via @max_iterations" do
      # Without a gas limit this would loop forever; with it, returns :failed
      tree = %UntilSuccess{child: AlwaysFail}
      assert {:failed, _} = Engine.tick(tree, new_model(), new_ctrl())
    end

    test "UntilFail with always-completing child terminates via @max_iterations" do
      tree = %UntilFail{child: AlwaysComplete}
      assert {:failed, _} = Engine.tick(tree, new_model(), new_ctrl())
    end
  end

  # ---------------------------------------------------------------------------
  # Leaf atom dispatch
  # ---------------------------------------------------------------------------

  describe "leaf module atom dispatches to call/2" do
    test "tick(AlwaysComplete, m, c) == {:complete, c}" do
      m = new_model()
      c = new_ctrl()
      assert Engine.tick(AlwaysComplete, m, c) == {:complete, c}
    end

    test "tick(AlwaysFail, m, c) == {:failed, c}" do
      m = new_model()
      c = new_ctrl()
      assert Engine.tick(AlwaysFail, m, c) == {:failed, c}
    end

    test "tick(AppendAction, m, c) appends to plan" do
      {status, ctrl} = Engine.tick(AppendAction, new_model(), new_ctrl())
      assert status == :complete
      assert ctrl.plan == [{:main, ["attack"]}]
    end
  end

  # ---------------------------------------------------------------------------
  # Leaf try/rescue isolation
  # ---------------------------------------------------------------------------

  describe "a leaf whose call/2 raises yields {:failed, controller} without crashing (try/rescue isolation)" do
    test "raising leaf returns {:failed, inbound_controller} — no crash" do
      inbound = %Controller{hints: %{foo: :bar, target: "dragon"}}
      {status, returned_ctrl} = Engine.tick(RaisingLeaf, new_model(), inbound)
      assert status == :failed
      # The inbound controller is returned unmodified (not the result of the failed call)
      assert returned_ctrl == inbound
    end

    test "test process does not crash when leaf raises" do
      tree = %Sequence{children: [RaisingLeaf, AlwaysComplete]}
      # If try/rescue is missing, this would crash the test process
      assert {:failed, _} = Engine.tick(tree, new_model(), new_ctrl())
    end
  end

  # ---------------------------------------------------------------------------
  # Controller threading across sibling ticks
  # ---------------------------------------------------------------------------

  describe "controller threads through sibling ticks" do
    test "action leaf mutation is observable in returned controller after siblings" do
      # Sequence: AppendAction, then another AppendAction
      # Both should run, plan should accumulate two entries
      tree = %Sequence{children: [AppendAction, AppendAction]}
      {status, ctrl} = Engine.tick(tree, new_model(), new_ctrl())
      assert status == :complete
      assert length(ctrl.plan) == 2
    end

    test "Selector threads controller through failing children before success" do
      # AlwaysFail (no mutation), then AppendAction (mutates plan)
      # The plan entry from AppendAction should be in the final controller
      tree = %Selector{children: [AlwaysFail, AppendAction]}
      {status, ctrl} = Engine.tick(tree, new_model(), new_ctrl())
      assert status == :complete
      assert ctrl.plan == [{:main, ["attack"]}]
    end
  end
end
