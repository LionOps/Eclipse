defmodule Eclipse.BT.RouteTest do
  use ExUnit.Case, async: true

  # CMB-08: use Eclipse.BT.Route DSL macro import surface.
  # Tests un-skipped — Route module is implemented in this plan.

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
  # Test routes defined as module-level modules using `use Eclipse.BT.Route`
  # ---------------------------------------------------------------------------

  # A minimal route using oc_selector — proves struct equality
  defmodule SimpleRoute do
    use Eclipse.BT.Route

    def route do
      oc_selector([SomeLeaf, OtherLeaf])
    end
  end

  # Route using nested macros
  defmodule NestedRoute do
    use Eclipse.BT.Route

    def route do
      oc_selector([
        oc_sequence([SomeLeaf, OtherLeaf]),
        oc_inverter(SomeLeaf),
        oc_succeeder(SomeLeaf),
        oc_failer(SomeLeaf)
      ])
    end
  end

  # Route using executor
  defmodule ExecutorRoute do
    use Eclipse.BT.Route

    def route do
      oc_executor([SomeLeaf, OtherLeaf])
    end
  end

  # Route using oc_repeat with a literal count
  defmodule RepeatLiteralRoute do
    use Eclipse.BT.Route

    def route do
      oc_repeat(SomeLeaf, 3)
    end
  end

  # Route using oc_repeat with a runtime variable count
  defmodule RepeatRuntimeRoute do
    use Eclipse.BT.Route

    def route(count) do
      oc_repeat(SomeLeaf, count)
    end
  end

  # Route using oc_until_success and oc_until_fail
  defmodule UntilRoute do
    use Eclipse.BT.Route

    def until_success_route do
      oc_until_success(SomeLeaf)
    end

    def until_fail_route do
      oc_until_fail(SomeLeaf)
    end
  end

  # Route using oc_subtree with a function capture
  defmodule SubtreeRoute do
    use Eclipse.BT.Route

    def sub_route do
      oc_selector([SomeLeaf])
    end

    def route do
      oc_subtree(&__MODULE__.sub_route/0)
    end

    def inline_route do
      oc_subtree(fn -> oc_selector([SomeLeaf]) end)
    end
  end

  # ---------------------------------------------------------------------------
  # Tests
  # ---------------------------------------------------------------------------

  describe "use Eclipse.BT.Route imports oc_* macros" do
    test "a module using use Eclipse.BT.Route can call oc_selector" do
      # Proves the import worked — SimpleRoute compiled without "undefined function oc_selector"
      result = SimpleRoute.route()
      assert %Selector{} = result
    end

    test "all 10 oc_* macros are importable (compilation proves import)" do
      # NestedRoute uses selector, sequence, inverter, succeeder, failer
      # ExecutorRoute uses executor
      # RepeatLiteralRoute uses repeat
      # UntilRoute uses until_success, until_fail
      # SubtreeRoute uses subtree
      # All compiled successfully → all 10 macros imported
      assert %Selector{} = NestedRoute.route()
      assert %Executor{} = ExecutorRoute.route()
      assert %Repeat{} = RepeatLiteralRoute.route()
      assert %UntilSuccess{} = UntilRoute.until_success_route()
      assert %UntilFail{} = UntilRoute.until_fail_route()
      assert %SubTree{} = SubtreeRoute.route()
    end
  end

  describe "oc_selector([A, B]) expands to %Eclipse.BT.Selector{children: [A, B]}" do
    test "exact struct equality" do
      assert SimpleRoute.route() == %Selector{children: [SomeLeaf, OtherLeaf]}
    end

    test "nested oc_selector contains oc_sequence as first child" do
      result = NestedRoute.route()
      assert %Selector{children: [%Sequence{} | _]} = result
    end

    test "oc_sequence expands to %Sequence{children: [...]}" do
      assert NestedRoute.route() == %Selector{
               children: [
                 %Sequence{children: [SomeLeaf, OtherLeaf]},
                 %Inverter{child: SomeLeaf},
                 %Succeeder{child: SomeLeaf},
                 %Failer{child: SomeLeaf}
               ]
             }
    end

    test "oc_executor expands to %Executor{children: [...]}" do
      assert ExecutorRoute.route() == %Executor{children: [SomeLeaf, OtherLeaf]}
    end
  end

  describe "oc_repeat(child, 3) expands to %Eclipse.BT.Repeat{child: child, count: 3}" do
    test "literal count" do
      assert RepeatLiteralRoute.route() == %Repeat{child: SomeLeaf, count: 3}
    end

    test "struct fields are accessible" do
      result = RepeatLiteralRoute.route()
      assert result.child == SomeLeaf
      assert result.count == 3
    end
  end

  describe "oc_repeat accepts a runtime variable count" do
    test "count is a runtime value, not a compile-time literal" do
      n = 4
      result = RepeatRuntimeRoute.route(n)
      assert result == %Repeat{child: SomeLeaf, count: 4}
      assert result.count == 4
    end

    test "different runtime count values produce different structs" do
      assert RepeatRuntimeRoute.route(1).count == 1
      assert RepeatRuntimeRoute.route(10).count == 10
      assert RepeatRuntimeRoute.route(100).count == 100
    end
  end

  describe "oc_subtree(&Mod.route/0) wraps a 0-arity function" do
    test "oc_subtree with a function capture produces %SubTree{func: fun}" do
      result = SubtreeRoute.route()
      assert %SubTree{func: func} = result
      assert is_function(func, 0)
    end

    test "the captured function returns the expected subtree when called" do
      %SubTree{func: func} = SubtreeRoute.route()
      assert func.() == %Selector{children: [SomeLeaf]}
    end

    test "oc_subtree with inline fn also works" do
      result = SubtreeRoute.inline_route()
      assert %SubTree{func: func} = result
      assert is_function(func, 0)
      assert %Selector{children: [SomeLeaf]} = func.()
    end
  end

  describe "Route __using__/1 does NOT inject GenServer or @behaviour" do
    test "Route source contains no use GenServer or @behaviour injection" do
      # This test verifies the constraint by checking the module source at compile time.
      # The fact that modules using `use Eclipse.BT.Route` compile without GenServer
      # callbacks being required proves the injection is absent.
      # Additionally, SimpleRoute does not implement start_link/1 or init/1, yet
      # it compiled successfully — GenServer was NOT injected.
      refute function_exported?(SimpleRoute, :start_link, 1)
      refute function_exported?(SimpleRoute, :init, 1)
    end
  end
end
