defmodule Eclipse.BT.Route do
  @moduledoc """
  DSL macro surface for BT route authors. `use Eclipse.BT.Route` imports
  the 10 `oc_*` node macros into the calling module.

  ## Usage

      defmodule MyCombatRoute do
        use Eclipse.BT.Plugin          # for plugin lifecycle
        use Eclipse.BT.Route           # imports oc_* macros

        def route do
          oc_selector([
            oc_sequence([CheckHp, AttackLeaf]),
            DefendLeaf
          ])
        end
      end

  Routes are plain functions returning a tree. Each call to a route
  function builds the tree fresh, which keeps route definitions stateless
  and testable via struct equality.

  ## Import surface

  `use Eclipse.BT.Route` imports these macros only. It does NOT inject
  `use GenServer` or `@behaviour` — route plugins separately declare
  `use Eclipse.Plugin`.

  | Macro              | Arity | Node struct produced         |
  |--------------------|-------|------------------------------|
  | `oc_selector/1`    | 1     | `%Eclipse.BT.Selector{}`     |
  | `oc_sequence/1`    | 1     | `%Eclipse.BT.Sequence{}`     |
  | `oc_inverter/1`    | 1     | `%Eclipse.BT.Inverter{}`     |
  | `oc_succeeder/1`   | 1     | `%Eclipse.BT.Succeeder{}`    |
  | `oc_failer/1`      | 1     | `%Eclipse.BT.Failer{}`       |
  | `oc_subtree/1`     | 1     | `%Eclipse.BT.SubTree{}`      |
  | `oc_executor/1`    | 1     | `%Eclipse.BT.Executor{}`     |
  | `oc_repeat/2`      | 2     | `%Eclipse.BT.Repeat{}`       |
  | `oc_until_success/1` | 1   | `%Eclipse.BT.UntilSuccess{}` |
  | `oc_until_fail/1`  | 1     | `%Eclipse.BT.UntilFail{}`    |
  """

  @doc """
  Builds a `%Eclipse.BT.Selector{children: children}` node.

  The Selector ticks children left-to-right, returning `:complete` on the
  first child that succeeds. If all children fail, returns `:failed`.
  Use this to express fallback / OR logic.
  """
  defmacro oc_selector(children) do
    quote do: %Eclipse.BT.Selector{children: unquote(children)}
  end

  @doc """
  Builds a `%Eclipse.BT.Sequence{children: children}` node.

  The Sequence ticks children left-to-right. The first child that fails halts
  the sequence with `:failed`. If all children succeed, returns `:complete`.
  Use this to express AND / step-by-step logic.
  """
  defmacro oc_sequence(children) do
    quote do: %Eclipse.BT.Sequence{children: unquote(children)}
  end

  @doc """
  Builds a `%Eclipse.BT.Inverter{child: child}` node.

  Flips the result of the child: `:complete` becomes `:failed` and vice versa.
  The controller from the child tick is preserved.
  """
  defmacro oc_inverter(child) do
    quote do: %Eclipse.BT.Inverter{child: unquote(child)}
  end

  @doc """
  Builds a `%Eclipse.BT.Succeeder{child: child}` node.

  Ticks the child and always returns `:complete` regardless of the child's
  result. The controller from the child tick is preserved.
  """
  defmacro oc_succeeder(child) do
    quote do: %Eclipse.BT.Succeeder{child: unquote(child)}
  end

  @doc """
  Builds a `%Eclipse.BT.Failer{child: child}` node.

  Ticks the child and always returns `:failed` regardless of the child's
  result. The controller from the child tick is preserved.
  """
  defmacro oc_failer(child) do
    quote do: %Eclipse.BT.Failer{child: unquote(child)}
  end

  @doc """
  Builds a `%Eclipse.BT.SubTree{func: func}` node.

  The engine calls `func.()` at tick time to obtain the subtree (lazy
  expansion). This allows modular route composition.

  ## Patterns

      # Function capture — evaluated at tick time:
      oc_subtree(&OtherRoute.route/0)

      # Inline anonymous function:
      oc_subtree(fn -> oc_selector([LeafA, LeafB]) end)

  The function MUST be 0-arity and return a valid BT node (struct or atom).
  """
  defmacro oc_subtree(func) do
    quote do: %Eclipse.BT.SubTree{func: unquote(func)}
  end

  @doc """
  Builds a `%Eclipse.BT.Executor{children: children}` node.

  Ticks ALL children regardless of their results. Returns `:complete` if
  ANY child returned `:complete`; `:failed` if ALL children returned
  `:failed`. The controller threads through all children.

  Note: controller mutations from ALL children (including failing ones)
  are accumulated. See `Eclipse.BT.Engine` moduledoc for details.
  """
  defmacro oc_executor(children) do
    quote do: %Eclipse.BT.Executor{children: unquote(children)}
  end

  @doc """
  Builds a `%Eclipse.BT.Repeat{child: child, count: count}` node.

  Ticks the child exactly `count` times, stopping early if the child
  returns `:failed`. Returns `:complete` after all iterations succeed.

  `count` may be any expression evaluating to a non-negative integer at
  route-build time — a literal, a variable, or a computed value. The engine
  clamps `count` to `Eclipse.BT.Engine`'s `@max_iterations` (10_000) as a
  defensive guard regardless of the supplied value.

  Examples:

      oc_repeat(AttackLeaf, 3)          # literal count

      n = compute_repeat_count()
      oc_repeat(AttackLeaf, n)          # runtime variable

  """
  defmacro oc_repeat(child, count) do
    quote do: %Eclipse.BT.Repeat{child: unquote(child), count: unquote(count)}
  end

  @doc """
  Builds a `%Eclipse.BT.UntilSuccess{child: child}` node.

  Loops the child until it returns `:complete`, then returns `:complete`.
  Bounded by `Eclipse.BT.Engine`'s `@max_iterations` (10_000) to prevent
  infinite loops when a leaf never changes state.
  """
  defmacro oc_until_success(child) do
    quote do: %Eclipse.BT.UntilSuccess{child: unquote(child)}
  end

  @doc """
  Builds a `%Eclipse.BT.UntilFail{child: child}` node.

  Loops the child until it returns `:failed`, then returns `:complete`.
  Bounded by `Eclipse.BT.Engine`'s `@max_iterations` (10_000) to prevent
  infinite loops when a leaf never changes state.
  """
  defmacro oc_until_fail(child) do
    quote do: %Eclipse.BT.UntilFail{child: unquote(child)}
  end

  @doc false
  defmacro __using__(_opts) do
    quote do
      import Eclipse.BT.Route,
        only: [
          oc_selector: 1,
          oc_sequence: 1,
          oc_inverter: 1,
          oc_succeeder: 1,
          oc_failer: 1,
          oc_subtree: 1,
          oc_executor: 1,
          oc_repeat: 2,
          oc_until_success: 1,
          oc_until_fail: 1
        ]
    end
  end
end
