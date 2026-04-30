defmodule Eclipse.TestPlugin.A do
  @moduledoc "Minimal test plugin with no deps."
  use Eclipse.Plugin, name: :test_plugin_a, deps: []
end

defmodule Eclipse.TestPlugin.B do
  @moduledoc "Test plugin that declares a dependency on Eclipse.TestPlugin.A."
  use Eclipse.Plugin, name: :test_plugin_b, deps: [Eclipse.TestPlugin.A]
end

defmodule Eclipse.TestPlugin.WithState do
  @moduledoc "Test plugin that overrides eclipse_init to add custom state keys."
  use Eclipse.Plugin, name: :test_plugin_with_state, deps: []

  @impl Eclipse.Plugin
  def eclipse_init(_opts) do
    {:ok, %{__eclipse__: %{name: :test_plugin_with_state, deps: []}, counter: 0}}
  end
end

defmodule Eclipse.TestPlugin.Crasher do
  @moduledoc "Test plugin that crashes on a :crash cast — used to verify crash isolation."
  use Eclipse.Plugin, name: :test_plugin_crasher, deps: []

  @impl GenServer
  def handle_cast(:crash, _state), do: raise("deliberate crash")
end

defmodule Eclipse.TestPlugin.WithConfig do
  @moduledoc "Test plugin with @eclipse_config schema and runtime/config state shape."
  use Eclipse.Plugin, name: :test_plugin_with_config, deps: []

  @eclipse_config [
    mount: [type: :atom, default: :horse],
    hp_threshold: [type: :pos_integer, default: 80]
  ]

  def __eclipse_config__, do: @eclipse_config

  @impl Eclipse.Plugin
  def eclipse_init(opts) do
    {:ok,
     %{
       __eclipse__: %{name: :test_plugin_with_config, deps: []},
       config: %{
         mount: Keyword.get(opts, :mount, :horse),
         hp_threshold: Keyword.get(opts, :hp_threshold, 80)
       },
       runtime: %{active: false}
     }}
  end
end

# ---------------------------------------------------------------------------
# Middleware test fixtures (Phase 05.2 Plan 03 — Req. 4, Req. 6)
# ---------------------------------------------------------------------------
# These exercise `use Eclipse.Middleware` and `Eclipse.Middleware.Chain.run/2`.
# They are pure-function `process/2` stages; the GenServer scaffolding from the
# `use` macro is not exercised here (the chain runner calls module functions
# directly — no GenServer hop on the hot path per CONTEXT.md D-07).

defmodule Eclipse.TestPlugin.MiddlewareFlagger do
  @moduledoc "Sets `:flagged` in segment.flags. For Req. 4 unit tests."
  use Eclipse.Middleware,
    name: :test_middleware_flagger,
    direction: [:server],
    priority: 100

  @impl Eclipse.Middleware
  def process(seg, _table), do: %{seg | flags: MapSet.put(seg.flags, :flagged)}
end

defmodule Eclipse.TestPlugin.MiddlewareGagSetter do
  @moduledoc "Sets `:gag` in segment.flags — used to assert Req. 6 (gag is a flag, not a halt)."
  use Eclipse.Middleware,
    name: :test_middleware_gag_setter,
    direction: [:server],
    priority: 50

  @impl Eclipse.Middleware
  def process(seg, _table), do: %{seg | flags: MapSet.put(seg.flags, :gag)}
end

defmodule Eclipse.TestPlugin.MiddlewareCrasher do
  @moduledoc "`process/2` deliberately raises — used to assert chain crash isolation."
  use Eclipse.Middleware,
    name: :test_middleware_crasher,
    direction: [:server],
    priority: 75

  @impl Eclipse.Middleware
  def process(_seg, _table), do: raise("deliberate middleware crash")
end

defmodule Eclipse.TestPlugin.MiddlewareThrower do
  @moduledoc "`process/2` `throw`s — exercises the chain runner's `catch` arm."
  use Eclipse.Middleware,
    name: :test_middleware_thrower,
    direction: [:server],
    priority: 76

  @impl Eclipse.Middleware
  def process(_seg, _table), do: throw(:deliberate_throw)
end

defmodule Eclipse.TestPlugin.MiddlewareBadReturn do
  @moduledoc """
  `process/2` returns a non-Segment value — exercises the chain runner's
  contract-violation pass-through arm (T-05.2-03-02 mitigation).
  """
  use Eclipse.Middleware,
    name: :test_middleware_bad_return,
    direction: [:server],
    priority: 77

  @impl Eclipse.Middleware
  def process(_seg, _table), do: :not_a_segment
end

defmodule Eclipse.TestPlugin.MiddlewareRecorder do
  @moduledoc """
  Forwards the segment it receives to the named test process
  `:test_middleware_recorder_target` so tests can assert which segment values
  reached the stage. Test code calls `Process.register(self(), :test_middleware_recorder_target)`
  in setup and `assert_receive {:recorded, segment}`.
  """
  use Eclipse.Middleware,
    name: :test_middleware_recorder,
    direction: [:server],
    priority: 200

  @impl Eclipse.Middleware
  def process(seg, _table) do
    if Process.whereis(:test_middleware_recorder_target) do
      send(:test_middleware_recorder_target, {:recorded, seg})
    end

    seg
  end
end

defmodule Eclipse.TestPlugin.MiddlewareUppercaser do
  @moduledoc "Uppercases line segment text. For ordered-execution tests."
  use Eclipse.Middleware,
    name: :test_middleware_uppercaser,
    direction: [:server],
    priority: 50

  @impl Eclipse.Middleware
  def process(%Eclipse.Segment{type: :line, raw_text: raw, stripped_text: stripped} = seg, _table) do
    %{seg | raw_text: String.upcase(raw), stripped_text: String.upcase(stripped)}
  end

  def process(seg, _table), do: seg
end

defmodule Eclipse.TestPlugin.MiddlewareNoTable do
  @moduledoc """
  Does NOT override `__eclipse_table__/0`. Verifies the default-`nil` injection
  from `use Eclipse.Middleware` (REVIEW REVISION — gemini Suggestion 1):
  middleware that don't own ETS compose with `PluginManager.middleware_chain/1`
  via the `nil`-tolerant table lookup helper landing in Plan 06.
  """
  use Eclipse.Middleware,
    name: :test_middleware_no_table,
    direction: [:server],
    priority: 100

  @impl Eclipse.Middleware
  def process(seg, nil), do: seg
  def process(seg, _other), do: seg
end

# ---------------------------------------------------------------------------
# Reactive plugin test fixtures (Phase 05.2 Plan 04 — Req. 8, Req. 9)
# ---------------------------------------------------------------------------
# These exercise the declarative `@trigger` surface added by Plan 04. They use
# only the trimmed reactive contract: `eclipse_init/1` + `@trigger`-annotated
# named arity-3 match handlers (per D-02, D-03, D-04, D-05, D-08, D-13, D-14).
#
# `__eclipse_register_triggers__/0` is generated by the macro and called from
# `init/1` after Registry registration; if `Eclipse.Triggers.register/1`
# (Plan 05) is not yet running the call no-ops via Process.whereis guard.

defmodule Eclipse.TestPlugin.ReactiveVitals do
  @moduledoc """
  Two-trigger fixture using both tuple-shorthand forms. Auto-ids per D-13:
  bare function names `:on_health` and `:on_vitals`. State updates via
  `{:ok, new_state}` (D-04 non-conditional shape).
  """
  use Eclipse.Plugin, name: :test_plugin_reactive_vitals, deps: []

  @trigger {:line, ~r/You have (\d+)\/(\d+) health/}
  def on_health([hp, max], _segment, state) do
    target = Map.get(state, :target)
    if target, do: send(target, {:trigger_fired, :on_health, [hp, max]})

    {:ok, %{state | hp: String.to_integer(hp), max_hp: String.to_integer(max)}}
  end

  @trigger {:gmcp, "Char.Vitals"}
  def on_vitals(_, %Eclipse.Segment{body: body}, state) do
    target = Map.get(state, :target)
    if target, do: send(target, {:trigger_fired, :on_vitals, body})
    {:ok, Map.merge(state, body || %{})}
  end

  @impl Eclipse.Plugin
  def eclipse_init(opts) do
    target = Keyword.get(opts, :target)

    {:ok,
     %{
       __eclipse__: %{name: :test_plugin_reactive_vitals, deps: []},
       hp: 0,
       max_hp: 0,
       target: target
     }}
  end
end

defmodule Eclipse.TestPlugin.ReactiveConditional do
  @moduledoc """
  `:conditional` effect fixture (D-09). Handler returns `{effect, new_state}`
  shape. Conditional triggers go through the macro-injected
  `handle_call({:resolve_conditional, ...})` clause, NOT the async
  handle_info path.
  """
  use Eclipse.Plugin, name: :test_plugin_reactive_conditional, deps: []

  @trigger source: :line, pattern: ~r/take (\d+) damage/, effect: :conditional
  def on_damage([dmg_str], _seg, state) do
    dmg = String.to_integer(dmg_str)
    effect = if dmg > 50, do: :gag, else: :none
    target = Map.get(state, :target)
    if target, do: send(target, {:conditional_fired, :on_damage, dmg, effect})
    {effect, state}
  end

  @impl Eclipse.Plugin
  def eclipse_init(opts) do
    target = Keyword.get(opts, :target)

    {:ok,
     %{
       __eclipse__: %{name: :test_plugin_reactive_conditional, deps: []},
       target: target
     }}
  end
end

defmodule Eclipse.TestPlugin.ReactiveStacked do
  @moduledoc """
  Two `@trigger`s stacked above the same function. Auto-ids per D-13:
  `:on_health_1` and `:on_health_2` (in declaration order).
  """
  use Eclipse.Plugin, name: :test_plugin_reactive_stacked, deps: []

  @trigger {:line, ~r/You have (\d+) health/}
  @trigger {:gmcp, "Char.Vitals"}
  def on_health(_captures, _seg, state), do: {:ok, state}

  @impl Eclipse.Plugin
  def eclipse_init(_opts) do
    {:ok, %{__eclipse__: %{name: :test_plugin_reactive_stacked, deps: []}}}
  end
end

defmodule Eclipse.TestPlugin.ReactiveZeroTriggers do
  @moduledoc """
  `use Eclipse.Plugin` with NO `@trigger` declarations. Pins the Req. 9
  acceptance criterion that a plugin with zero declared triggers receives
  zero `{:trigger_match, ...}` messages (the macro's catch-all handle_info
  silently drops anything that isn't a recognized framework message).
  """
  use Eclipse.Plugin, name: :test_plugin_reactive_zero_triggers, deps: []

  @impl Eclipse.Plugin
  def eclipse_init(_opts) do
    {:ok,
     %{
       __eclipse__: %{name: :test_plugin_reactive_zero_triggers, deps: []},
       count: 0
     }}
  end
end

defmodule Eclipse.TestPlugin.ConditionalReplacer do
  @moduledoc """
  Phase 05.3 IN-03 fixture — a `:conditional` trigger whose resolver returns
  `{{:replace, fun}, new_state}`. Used to verify that:
    1. The replacement IS applied to the segment (correct output text).
    2. NO `{:trigger_match, ...}` notification is sent (WR-04 documented
       suppression: the synchronous GenServer.call IS the notification).
  """
  use Eclipse.Plugin, name: :test_plugin_conditional_replacer, deps: []

  @trigger source: :line, pattern: ~r/replace me/, effect: :conditional
  def on_replace(_, _seg, state) do
    {{:replace, fn _captures, _seg -> "REPLACED" end}, state}
  end

  @impl Eclipse.Plugin
  def eclipse_init(_opts) do
    {:ok, %{__eclipse__: %{name: :test_plugin_conditional_replacer, deps: []}}}
  end
end

defmodule Eclipse.TestPlugin.BadShapeConditional do
  @moduledoc """
  Conditional resolver that returns an invalid shape — exercises the
  TriggerDispatcher's "other -> log + fail-open" arm (D-22 fallback for
  malformed handler returns).
  """
  use GenServer

  def init(_), do: {:ok, %{}}
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts)

  def handle_call({:resolve_conditional, _id, _captures, _seg}, _from, state) do
    # Garbage return shape — should be {effect, new_state}.
    {:reply, :not_an_effect_tuple, state}
  end
end

defmodule Eclipse.TestPlugin.NonRespondingConditional do
  @moduledoc """
  Phase 05.2 Plan 05 — exercises the conditional-resolver 50ms timeout
  fail-open path (D-21 + D-22). The handler sleeps 200ms before returning,
  so the dispatcher's `GenServer.call/3` exits with `{:timeout, _}` and
  the dispatcher logs + falls back to `:none` (segment passes through
  unchanged).
  """
  use Eclipse.Plugin, name: :test_plugin_non_responding_conditional, deps: []

  @trigger source: :line, pattern: ~r/slow trigger/, effect: :conditional
  def on_slow(_, _seg, state) do
    Process.sleep(200)
    {:gag, state}
  end

  @impl Eclipse.Plugin
  def eclipse_init(_opts) do
    {:ok, %{__eclipse__: %{name: :test_plugin_non_responding_conditional, deps: []}}}
  end
end

defmodule Eclipse.TestPlugin.ReactiveMultiClause do
  @moduledoc """
  REVIEW REVISION (gemini + opencode Concern #1) — Multi-clause function
  regression for the D-13 counter-cursor strategy. Stacked `@trigger`s
  above a TWO-CLAUSE function definition. Auto-ids `:on_event_1` and
  `:on_event_2`. Both clauses dispatch correctly via `apply/3` +
  pattern-matching on captures: clause A matches ["100"], clause B
  matches anything else.
  """
  use Eclipse.Plugin, name: :test_plugin_reactive_multi_clause, deps: []

  @trigger {:line, ~r/health (\d+)/}
  @trigger {:line, ~r/mana (\d+)/}
  def on_event(["100"], _seg, state) do
    target = Map.get(state, :target)
    if target, do: send(target, {:multi_clause_fired, :clause_a})
    {:ok, %{state | hits_a: state.hits_a + 1}}
  end

  def on_event([_other], _seg, state) do
    target = Map.get(state, :target)
    if target, do: send(target, {:multi_clause_fired, :clause_b})
    {:ok, %{state | hits_b: state.hits_b + 1}}
  end

  @impl Eclipse.Plugin
  def eclipse_init(opts) do
    target = Keyword.get(opts, :target)

    {:ok,
     %{
       __eclipse__: %{name: :test_plugin_reactive_multi_clause, deps: []},
       target: target,
       hits_a: 0,
       hits_b: 0
     }}
  end
end

# ---------------------------------------------------------------------------
# Phase 05.3 D-14 — supervised-start helper for the plugin test sweep (D-12).
# Wraps Eclipse.PluginSupervisor.start_plugin/2 with a symmetric on_exit
# stop. Each test gets its own supervised plugin pid owning its ETS table;
# teardown runs through the heir/transfer flow that Plan 03 (D-08) makes
# deterministic.
# ---------------------------------------------------------------------------
defmodule Eclipse.TestPlugins.Support do
  @moduledoc false

  @doc """
  Start a plugin under Eclipse.PluginSupervisor and register a symmetric
  on_exit stop. Returns the pid so the test can monitor or interrogate it.
  """
  @spec start_supervised_plugin(module(), keyword()) :: pid()
  def start_supervised_plugin(module, opts \\ []) when is_atom(module) and is_list(opts) do
    {:ok, pid} = Eclipse.PluginSupervisor.start_plugin(module, opts)

    ExUnit.Callbacks.on_exit(fn ->
      if Process.alive?(pid) do
        _ = Eclipse.PluginSupervisor.stop_plugin(module)
      end
    end)

    pid
  end
end
