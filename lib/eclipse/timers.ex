defmodule Eclipse.Timers do
  @moduledoc """
  Singleton GenServer providing imperative timer scheduling for plugin
  authors. Wraps BEAM's stdlib timer primitives with a caller-monitor
  sweep so plugins don't have to write `terminate/2` cancel boilerplate.

  ## Public API

      Eclipse.Timers.schedule_after(delay_ms, msg)   :: reference()
      Eclipse.Timers.schedule_every(interval_ms, msg) :: reference()
      Eclipse.Timers.cancel(ref)                      :: :ok

  ## Message envelope

  The user-specified term is delivered to the caller verbatim — no
  `{:eclipse_timer, ref, msg}` wrapping. Caller writes a normal
  `handle_info(msg, state)` clause:

      ref = Eclipse.Timers.schedule_after(5_000, {:tick, :hp_check})

      def handle_info({:tick, :hp_check}, state) do
        # ...
      end

  ## Auto-cancel on caller :DOWN

  The GenServer monitors callers that schedule `schedule_every/2` timers.
  On caller `:DOWN`, it cancels every recurring ref the caller owns so
  the underlying Erlang `:timer` server process is freed. Plugin authors
  do not need a `terminate/2` cancel callback.

  This guarantee is **scoped to recurring timers**. One-shot
  (`schedule_after/2`) timers are not tracked in GS state, because
  `Process.send_after/3` to a dead pid silently drops the message —
  there is no leak source to plug. Recurring (`schedule_every/2`) timers
  ARE tracked because `:timer.send_interval/3` keeps the underlying
  Erlang `:timer` server process alive indefinitely until explicitly
  cancelled.

  ## Asymmetric ref tracking

  The state map is asymmetric by design. Only `:schedule_every` refs
  occupy `state.refs` / `state.callers`.
  `cancel/1` on a `:schedule_every` ref looks up the kind, calls
  `:timer.cancel/1`, and prunes the state map. `cancel/1` on a
  `:schedule_after` ref takes the unknown-ref code path and calls
  `Process.cancel_timer/1` directly (returns harmlessly if the timer
  already fired or the ref was never a BEAM timer ref). The user-facing
  semantic is uniform: `cancel/1` always returns `:ok`.

  ## Stale in-flight messages

  After `cancel/1`, a message already enqueued in the caller's mailbox
  may still arrive. Caller writes a catch-all clause to ignore stale
  ticks, or matches on a correlation token embedded in the message
  payload.

  ## Primitive contrast — user timers vs chain-cursor timers

  Two distinct timer primitives live in Eclipse, with intentionally
  inverted destination conventions:

    * `Eclipse.Timers` (this module) uses **pid destinations** (the
      caller's pid) exclusively. A new plugin GS after hot reload has a
      fresh pid, so any in-flight ghost messages from a previous
      incarnation land in the dead-pid mailbox via silent drop.

    * Chain-cursor timers in
      `Eclipse.Middleware.TriggerDispatcher.ChainRunner` use a
      **registered-name destination** (`Eclipse.Middleware.TriggerDispatcher`)
      deliberately, so ghost timers after dispatcher restart land in
      the new dispatcher and get dropped on a correlation-ref
      mismatch.

  Do not cross the patterns. The CLAUDE.md "Timers & cancellation"
  invariant section documents both conventions side by side.

  ## Hot-path

  The GS is **bypassed on the hot path** — timer messages flow
  caller-pid → caller-pid via BEAM's timer infrastructure. The GS is
  consulted only on the `schedule_*` / `cancel/1` calls and on `:DOWN`.
  This respects the CLAUDE.md invariant "no GenServer hop on the hot
  path".
  """

  use GenServer

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Start the singleton timers GenServer.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @doc """
  Schedule `msg` for delivery to the caller after `delay_ms` milliseconds.

  Returns a `reference()` the caller can pass to `cancel/1` to abort
  delivery (provided the message has not already fired). The ref is
  the raw BEAM timer ref returned by `Process.send_after/3`. It is NOT
  tracked in GS state — see the moduledoc "Asymmetric ref tracking"
  section for the rationale.

  Delay of `0` is permitted (BEAM standard) — the message lands as soon
  as the scheduler picks the caller process.
  """
  @spec schedule_after(non_neg_integer(), term()) :: reference()
  def schedule_after(delay_ms, msg) when is_integer(delay_ms) and delay_ms >= 0 do
    GenServer.call(__MODULE__, {:schedule_after, self(), delay_ms, msg})
  end

  @doc """
  Schedule `msg` for repeated delivery to the caller every `interval_ms`
  milliseconds. Uses `:timer.send_interval/3` with the caller pid as the
  explicit destination, so the Nth message fires at approximately
  `N * interval_ms` since `schedule_every/2` was called (drift-free).

  Returns the underlying `:timer` TRef (an opaque `{:interval, ref()}`
  tuple per the Erlang `:timer` module contract). Tracked in GS state
  so the caller-monitor sweep can cancel the recurring timer when the
  caller process exits.
  """
  @spec schedule_every(pos_integer(), term()) :: :timer.tref()
  def schedule_every(interval_ms, msg) when is_integer(interval_ms) and interval_ms > 0 do
    GenServer.call(__MODULE__, {:schedule_every, self(), interval_ms, msg})
  end

  @doc """
  Cancel a timer ref returned by `schedule_after/2` or `schedule_every/2`.
  Always returns `:ok`.

  Accepts both bare `reference()` values (the shape returned by
  `schedule_after/2`) and `:timer.tref()` tuples (the shape returned by
  `schedule_every/2`). For known `:schedule_every` refs the call routes
  through `:timer.cancel/1` and prunes the GS state map. For unknown
  refs (e.g. one-shot refs which are NOT tracked, or refs whose timers
  already fired) the call routes through `Process.cancel_timer/1` for
  the bare-reference shape, or `:timer.cancel/1` for the tuple shape;
  both are harmless no-ops when the timer has already fired.

  Stale-in-flight messages may still arrive after `cancel/1` returns —
  see the moduledoc "Stale in-flight messages" section.
  """
  @spec cancel(reference() | :timer.tref() | term()) :: :ok
  def cancel(ref) when is_reference(ref) do
    GenServer.call(__MODULE__, {:cancel, ref})
  end

  def cancel({:interval, _} = tref) do
    GenServer.call(__MODULE__, {:cancel, tref})
  end

  def cancel({:once, _} = tref) do
    GenServer.call(__MODULE__, {:cancel, tref})
  end

  # Permissive catch-all: any term that is not a recognised ref shape is a
  # silent no-op. Preserves the docstring's "always returns :ok" contract
  # against unknown values (nil, pid, future Erlang TRef variants).
  def cancel(_other), do: :ok

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init(:ok) do
    {:ok,
     %{
       # ref => {:schedule_every, caller_pid}
       # Only `:schedule_every` refs appear here. The kind tuple shape
       # is retained for forward-compatibility if a future timer kind
       # needs to be tracked.
       refs: %{},
       # caller_pid => MapSet.t(ref) — only `:schedule_every` refs.
       callers: %{},
       # caller_pid => monitor_ref — idempotent per caller.
       monitors: %{}
     }}
  end

  @impl GenServer
  def handle_call({:schedule_after, caller, ms, msg}, _from, state) do
    # `Process.send_after/3` arg order is `(dest, msg, ms)`. The ref is
    # returned directly and NOT tracked in state — see moduledoc
    # "Asymmetric ref tracking".
    ref = Process.send_after(caller, msg, ms)
    {:reply, ref, state}
  end

  def handle_call({:schedule_every, caller, ms, msg}, _from, state) do
    # `:timer.send_interval/3` arg order is `(time_ms, pid, msg)` —
    # DIFFERENT order from `Process.send_after/3`. The arity-3 form with
    # explicit pid as the 3rd arg is mandatory; the arity-2 form would
    # send to `self()` of this GenServer, which is the wrong target.
    {:ok, ref} = :timer.send_interval(ms, caller, msg)
    new_state = track(state, caller, ref)
    {:reply, ref, new_state}
  end

  def handle_call({:cancel, ref}, _from, state) do
    case Map.pop(state.refs, ref) do
      {nil, _refs} ->
        # Unknown ref — either a `:schedule_after` ref (not tracked) or
        # a `:schedule_every` ref whose timer already fired and pruned
        # itself, or a ref that was never a BEAM timer ref at all.
        # Dispatch to the correct stdlib cancel primitive based on the
        # ref's shape: `:timer.cancel/1` for opaque TRef tuples,
        # `Process.cancel_timer/1` for bare references. Both are
        # harmless no-ops when the timer has already fired.
        _ = safe_cancel(ref)
        {:reply, :ok, state}

      {{:schedule_every, caller}, new_refs} ->
        _ = :timer.cancel(ref)
        new_state = untrack(%{state | refs: new_refs}, caller, ref)
        {:reply, :ok, new_state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, _mon_ref, :process, caller, _reason}, state) do
    caller_refs = Map.get(state.callers, caller, MapSet.new())

    Enum.each(caller_refs, fn ref ->
      _ = :timer.cancel(ref)
    end)

    refs_pruned =
      Enum.reduce(caller_refs, state.refs, fn ref, acc ->
        Map.delete(acc, ref)
      end)

    new_state = %{
      state
      | refs: refs_pruned,
        callers: Map.delete(state.callers, caller),
        monitors: Map.delete(state.monitors, caller)
    }

    {:noreply, new_state}
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Track a `:schedule_every` ref. Idempotently monitors the caller; the
  # monitor ref is cached so subsequent recurring schedules from the same
  # caller don't accumulate monitor refs.
  defp track(state, caller, ref) do
    monitors =
      case Map.get(state.monitors, caller) do
        nil ->
          mon = Process.monitor(caller)
          Map.put(state.monitors, caller, mon)

        _existing ->
          state.monitors
      end

    callers =
      Map.update(
        state.callers,
        caller,
        MapSet.new([ref]),
        &MapSet.put(&1, ref)
      )

    refs = Map.put(state.refs, ref, {:schedule_every, caller})

    %{state | refs: refs, callers: callers, monitors: monitors}
  end

  # Remove a `:schedule_every` ref from the per-caller MapSet. When the
  # MapSet becomes empty, demonitor and drop the caller's entries from
  # both `callers` and `monitors` so a long-running plugin that
  # repeatedly schedules-and-cancels doesn't accumulate stale entries.
  defp untrack(state, caller, ref) do
    case Map.get(state.callers, caller) do
      nil ->
        state

      set ->
        pruned = MapSet.delete(set, ref)

        if MapSet.size(pruned) == 0 do
          case Map.get(state.monitors, caller) do
            nil -> :ok
            mon -> Process.demonitor(mon, [:flush])
          end

          %{
            state
            | callers: Map.delete(state.callers, caller),
              monitors: Map.delete(state.monitors, caller)
          }
        else
          %{state | callers: Map.put(state.callers, caller, pruned)}
        end
    end
  end

  # Cancel a timer ref of either shape: bare BEAM `reference()` (from
  # `Process.send_after/3`) or `{:interval, _}` / `{:once, _}` opaque
  # TRef tuple (from `:timer.send_interval/3` / `:timer.send_after/3`).
  # Both stdlib primitives are no-ops if the timer already fired; the
  # rescue clause defends against malformed refs that were never a
  # live BEAM timer.
  #
  # `:timer.tref()` is an opaque type, so the tuple-pattern branch
  # peeks inside the opaqueness deliberately — the public `cancel/2`
  # head already validated the shape. Dialyzer's `call_without_opaque`
  # warning on the `:timer.cancel/1` call is suppressed for this
  # function only.
  @dialyzer {:no_opaque, safe_cancel: 1}
  defp safe_cancel(ref) when is_reference(ref) do
    Process.cancel_timer(ref)
  rescue
    ArgumentError -> false
  end

  defp safe_cancel({tag, _} = tref) when tag in [:interval, :once] do
    :timer.cancel(tref)
  rescue
    _ -> {:error, :badarg}
  end
end
