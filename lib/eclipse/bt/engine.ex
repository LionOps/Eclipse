defmodule Eclipse.BT.Engine do
  @moduledoc """
  Pure behavior tree tick engine. No side effects, no processes.

  `tick/3` recursively dispatches over BT node structs and returns
  `{:complete | :failed, controller}`. The controller threads through
  all child ticks, accumulating mutations (e.g. plan append) from actions.

  ## Purity contract

  `tick/3` is a pure function: it reads the model (immutable snapshot)
  and returns a (possibly mutated) controller. It does not write to ETS,
  send messages, or cause any observable side effects. All command dispatch
  happens in `Eclipse.BT.Loop` after the tick completes.

  ## Leaf node dispatch

  Leaf nodes are bare module atoms implementing `Eclipse.BT.Node`. The engine
  delegates via `node_module.call(model, controller)`. The leaf module atom IS
  the node reference — no separate registration required. The `is_atom/1`
  guard clause is always the LAST `def tick` head (after all struct-matching
  heads); struct pattern-matches take priority.

  ## Leaf error isolation

  Leaf `Node.call/2` is wrapped in `try/rescue`. If a leaf raises, the engine
  logs one `Logger.warning/1` and returns `{:failed, controller}` — the
  controller passed IN, unmodified. One buggy leaf cannot crash the tick or
  the Loop process.

  ## Iteration gas limit

  `@max_iterations 10_000` bounds all looping nodes (`UntilSuccess`,
  `UntilFail`, `Repeat`). If a loop reaches the cap without its stop
  condition, the engine returns `{:failed, controller}` and emits one
  `Logger.warning/1` naming the node type and the cap. This is a
  belt-and-suspenders guard against a leaf that never changes state.

  ## Empty-children semantics

  - `%Selector{children: []}` returns `{:failed, controller}` — vacuous
    selector: no child completed.
  - `%Sequence{children: []}` returns `{:complete, controller}` — vacuous
    truth: all (zero) children completed.
  """

  require Logger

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

  @max_iterations 10_000

  @type result :: {:complete | :failed, Eclipse.BT.Controller.t()}

  @spec tick(term(), Eclipse.BT.Model.t(), Eclipse.BT.Controller.t()) :: result()

  # ---------------------------------------------------------------------------
  # Selector: try children left-to-right; first :complete wins; all fail → :failed
  # ---------------------------------------------------------------------------
  def tick(%Selector{children: children}, model, controller) do
    Enum.reduce_while(children, {:failed, controller}, fn child, {_, acc_ctrl} ->
      case tick(child, model, acc_ctrl) do
        {:complete, new_ctrl} -> {:halt, {:complete, new_ctrl}}
        {:failed, new_ctrl} -> {:cont, {:failed, new_ctrl}}
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Sequence: tick children; first :failed halts; all complete → :complete
  # ---------------------------------------------------------------------------
  def tick(%Sequence{children: children}, model, controller) do
    Enum.reduce_while(children, {:complete, controller}, fn child, {_, acc_ctrl} ->
      case tick(child, model, acc_ctrl) do
        {:complete, new_ctrl} -> {:cont, {:complete, new_ctrl}}
        {:failed, new_ctrl} -> {:halt, {:failed, new_ctrl}}
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Inverter: flip :complete ↔ :failed; controller from child tick preserved
  # ---------------------------------------------------------------------------
  def tick(%Inverter{child: child}, model, controller) do
    case tick(child, model, controller) do
      {:complete, new_ctrl} -> {:failed, new_ctrl}
      {:failed, new_ctrl} -> {:complete, new_ctrl}
    end
  end

  # ---------------------------------------------------------------------------
  # Succeeder: tick child, force :complete
  # ---------------------------------------------------------------------------
  def tick(%Succeeder{child: child}, model, controller) do
    {_, new_ctrl} = tick(child, model, controller)
    {:complete, new_ctrl}
  end

  # ---------------------------------------------------------------------------
  # Failer: tick child, force :failed
  # ---------------------------------------------------------------------------
  def tick(%Failer{child: child}, model, controller) do
    {_, new_ctrl} = tick(child, model, controller)
    {:failed, new_ctrl}
  end

  # ---------------------------------------------------------------------------
  # SubTree: call 0-arity func to obtain subtree, then tick it
  # ---------------------------------------------------------------------------
  def tick(%SubTree{func: func}, model, controller) when is_function(func, 0) do
    tick(func.(), model, controller)
  end

  def tick(%SubTree{func: nil}, _model, controller) do
    Logger.warning("Eclipse.BT.Engine: SubTree has nil func — returning :failed")
    {:failed, controller}
  end

  def tick(%SubTree{func: func}, _model, controller) do
    Logger.warning(
      "Eclipse.BT.Engine: SubTree func is not 0-arity (got #{inspect(func)}) — returning :failed"
    )

    {:failed, controller}
  end

  # ---------------------------------------------------------------------------
  # Executor: run ALL children regardless of result; :complete if ANY child
  # completed, else :failed. Controller threads through all.
  # ---------------------------------------------------------------------------
  def tick(%Executor{children: children}, model, controller) do
    {any_complete, final_ctrl} =
      Enum.reduce(children, {false, controller}, fn child, {succeeded, acc_ctrl} ->
        case tick(child, model, acc_ctrl) do
          {:complete, new_ctrl} -> {true, new_ctrl}
          {:failed, new_ctrl} -> {succeeded, new_ctrl}
        end
      end)

    if any_complete, do: {:complete, final_ctrl}, else: {:failed, final_ctrl}
  end

  # ---------------------------------------------------------------------------
  # Repeat: run child exactly count times; fail-fast on :failed.
  # Clamped to @max_iterations regardless of the supplied count value.
  # count <= 0 returns :complete immediately (vacuous truth — zero iterations).
  # ---------------------------------------------------------------------------
  def tick(%Repeat{count: count}, _model, controller) when count <= 0 do
    Logger.warning(
      "Eclipse.BT.Engine: Repeat count=#{count} (non-positive) — returning :complete (vacuous truth)"
    )

    {:complete, controller}
  end

  def tick(%Repeat{child: child, count: count}, model, controller) do
    effective_count = min(count, @max_iterations)

    Enum.reduce_while(1..effective_count//1, {:complete, controller}, fn _, {_, acc_ctrl} ->
      case tick(child, model, acc_ctrl) do
        {:complete, new_ctrl} -> {:cont, {:complete, new_ctrl}}
        {:failed, new_ctrl} -> {:halt, {:failed, new_ctrl}}
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # UntilSuccess: loop child until :complete, then return :complete. Bounded.
  # ---------------------------------------------------------------------------
  def tick(%UntilSuccess{child: child}, model, controller) do
    tick_until(child, model, controller, :complete, 0)
  end

  # ---------------------------------------------------------------------------
  # UntilFail: loop child until :failed, then return :complete. Bounded.
  # ---------------------------------------------------------------------------
  def tick(%UntilFail{child: child}, model, controller) do
    tick_until(child, model, controller, :failed, 0)
  end

  # ---------------------------------------------------------------------------
  # Leaf node: bare module atom implementing Eclipse.BT.Node.
  # MUST be LAST function head — after all struct matches.
  # Wrapped in try/rescue to isolate buggy leaves.
  # ---------------------------------------------------------------------------
  def tick(node_module, model, controller) when is_atom(node_module) do
    node_module.call(model, controller)
  rescue
    e ->
      Logger.warning(
        "Eclipse.BT.Engine: leaf #{inspect(node_module)} raised #{inspect(e)}; treating as :failed"
      )

      {:failed, controller}
  end

  # ---------------------------------------------------------------------------
  # Private: tick_until/5 — shared loop for UntilSuccess and UntilFail.
  # stop_on: :complete (UntilSuccess) or :failed (UntilFail).
  # Carries an iteration counter; at @max_iterations, returns {:failed, ctrl}.
  # ---------------------------------------------------------------------------
  defp tick_until(_child, _model, controller, _stop_on, iter) when iter >= @max_iterations do
    Logger.warning(
      "Eclipse.BT.Engine: UntilSuccess/UntilFail reached @max_iterations (#{@max_iterations}) after #{iter} iterations; returning :failed"
    )

    {:failed, controller}
  end

  defp tick_until(child, model, controller, stop_on, iter) do
    case tick(child, model, controller) do
      {^stop_on, new_ctrl} ->
        {:complete, new_ctrl}

      {_, new_ctrl} ->
        tick_until(child, model, new_ctrl, stop_on, iter + 1)
    end
  end
end
