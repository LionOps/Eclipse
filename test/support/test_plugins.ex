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
# Middleware test fixtures (Req. 4, Req. 6)
# ---------------------------------------------------------------------------
# These exercise `use Eclipse.Middleware` and `Eclipse.Middleware.Chain.run/2`.
# They are pure-function `process/2` stages; the GenServer scaffolding from the
# `use` macro is not exercised here (the chain runner calls module functions
# directly — no GenServer hop on the hot path).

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
  contract-violation pass-through arm.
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
  from `use Eclipse.Middleware`: middleware that don't own ETS compose with
  `PluginManager.middleware_chain/1` via the `nil`-tolerant table lookup helper.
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
# Reactive plugin test fixtures (oc_match / oc_then decorator surface)
# ---------------------------------------------------------------------------
# These exercise the declarative chain decorator surface — `oc_match`,
# `oc_then`, `oc_then_maybe` bare macros + `@pattern` module attribute.
# Direction and effect are positional atom flags on the `oc_match` macro
# itself (e.g. `oc_match SPEC, :client, :replace, "value"`). The fixtures
# cover:
#   * length-1 chains with `:none` / `:gag` / `:replace` / `:conditional`
#     effects (e.g. `ReactiveVitals`, `ReactiveConditional`);
#   * length-N chains across `:line` / `:prompt` boundaries (e.g.
#     `ReactiveStacked` for stacked oc_match auto-ids on one def);
#   * `:replace` with a NAMED `&__MODULE__.fun/2` reference (e.g.
#     `AliasReplacer` — safe round-trip through module-attribute storage);
#   * client-direction aliases via `oc_match SPEC, :client, :replace, ...`.
#
# Handler arity is `(captures, segment, conn_pid, state)`; captures is a
# `%Eclipse.MatchContext{}` and the `merged` map is step-keyed
# (`%{step_name => %{capture_key => value}}`).
#
# `__eclipse_register_chains__/0` is generated by the macro and called from
# `init/1` after Registry registration; if `Eclipse.Middleware.TriggerDispatcher`
# is not yet running the call no-ops via `Process.whereis/1` guard.

defmodule Eclipse.TestPlugin.ReactiveVitals do
  @moduledoc """
  Two-chain fixture using tuple-shorthand `oc_match`. Auto-ids: bare function
  names `:on_health` and `:on_vitals`. State updates via `{:ok, new_state}`.
  """
  use Eclipse.Plugin, name: :test_plugin_reactive_vitals, deps: []

  oc_match({:line, ~r/You have (\d+)\/(\d+) health/})

  def on_health(
        %Eclipse.MatchContext{frames: [%Eclipse.MatchContext.Frame{captures: caps}]},
        _segment,
        _conn_pid,
        state
      ) do
    [hp, max] = caps_as_list(caps)
    target = Map.get(state, :target)
    if target, do: send(target, {:trigger_fired, :on_health, [hp, max]})

    {:ok, %{state | hp: String.to_integer(hp), max_hp: String.to_integer(max)}}
  end

  oc_match({:gmcp, "Char.Vitals"})

  def on_vitals(_ctx, %Eclipse.Segment{body: body}, _conn_pid, state) do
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

  # caps_as_list/1: when match_chain_step's regex has no named groups, captures
  # arrive as a positional list inside the MatchContext frame.
  defp caps_as_list(caps) when is_list(caps), do: caps

  defp caps_as_list(caps) when is_map(caps) do
    caps
    |> Enum.sort_by(fn {k, _v} -> to_string(k) end)
    |> Enum.map(fn {_k, v} -> v end)
  end
end

defmodule Eclipse.TestPlugin.ReactiveConditional do
  @moduledoc """
  `:conditional` effect fixture. Handler returns `{effect, new_state}` shape.
  Conditional handlers STAY arity-3 — they go through the macro-injected
  `handle_call({:resolve_conditional, ...})` clause, NOT the async handle_info
  path. `conn_pid` is NOT threaded for conditional resolvers.
  """
  use Eclipse.Plugin, name: :test_plugin_reactive_conditional, deps: []

  oc_match({:line, ~r/take (\d+) damage/}, :conditional)

  def on_damage(%Eclipse.MatchContext{frames: [%{captures: [dmg_str]} | _]}, _seg, state) do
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
  Two chains stacked above the same function. Auto-ids: `:on_health_1` and
  `:on_health_2` (in declaration order). The macro generates delegate
  functions `:on_health_1/4` and `:on_health_2/4` that forward to the user's
  `:on_health/4`.
  """
  use Eclipse.Plugin, name: :test_plugin_reactive_stacked, deps: []

  oc_match({:line, ~r/You have (\d+) health/})
  oc_match({:gmcp, "Char.Vitals"})
  def on_health(_captures, _seg, _conn_pid, state), do: {:ok, state}

  @impl Eclipse.Plugin
  def eclipse_init(_opts) do
    {:ok, %{__eclipse__: %{name: :test_plugin_reactive_stacked, deps: []}}}
  end
end

defmodule Eclipse.TestPlugin.ReactiveZeroTriggers do
  @moduledoc """
  `use Eclipse.Plugin` with NO chain declarations. Pins the acceptance
  criterion that a plugin with zero declared chains receives zero
  `{:trigger_match, ...}` messages (the macro's catch-all handle_info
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
  A `:conditional` chain whose resolver returns `{{:replace, fun}, new_state}`.
  Used to verify that:
    1. The replacement IS applied to the segment.
    2. NO `{:trigger_match, ...}` notification is sent (the synchronous
       GenServer.call IS the notification).
  """
  use Eclipse.Plugin, name: :test_plugin_conditional_replacer, deps: []

  oc_match({:line, ~r/replace me/}, :conditional)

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
  TriggerDispatcher's "other -> log + fail-open" arm (fallback for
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

defmodule Eclipse.TestPlugin.MalformedReplaceConditional do
  @moduledoc """
  Conditional resolver that returns `{{:replace, "not_a_function"}, state}`
  (the second tuple element is not a 2-arity function, so the post-wrap
  apply_effect/3 dispatch has no head that matches without the catchall).

  The auto-injected plugin.ex `handle_call({:resolve_conditional, ...})`
  accepts any `{{:replace, _} = effect, new_state}` and forwards it to
  the dispatcher. Without the apply_effect/3 catchall, the recursive
  call after wrap_resolved_effect/4 hits FunctionClauseError and crashes
  the conn process.

  Pins the catchall behavior.
  """
  use GenServer

  def init(_), do: {:ok, %{}}
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts)

  def handle_call({:resolve_conditional, _id, _captures, _seg}, _from, state) do
    # Malformed: looks like a {:replace, _} tuple but the value isn't a function.
    {:reply, {{:replace, "not_a_function"}, state}, state}
  end
end

defmodule Eclipse.TestPlugin.NonRespondingConditional do
  @moduledoc """
  Exercises the conditional-resolver 50ms timeout fail-open path. The handler
  sleeps 200ms before returning, so the dispatcher's `GenServer.call/3` exits
  with `{:timeout, _}` and the dispatcher logs + falls back to `:none` (segment
  passes through unchanged).

  The 200ms sleep must remain strictly greater than
  `Eclipse.Middleware.TriggerDispatcher.@conditional_timeout` (currently 50ms)
  for this fixture to exercise the timeout path. If `@conditional_timeout` is
  ever bumped (e.g., to 200ms via Application config), update the sleep here
  too or this test will silently flip from "exercises the timeout arm" to
  "races the dispatcher and sometimes returns :gag", masking the fail-open
  behavior the test is supposed to pin.
  """
  use Eclipse.Plugin, name: :test_plugin_non_responding_conditional, deps: []

  oc_match({:line, ~r/slow trigger/}, :conditional)

  def on_slow(_, _seg, state) do
    # Must stay > Eclipse.Middleware.TriggerDispatcher.@conditional_timeout (50ms).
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
  Multi-clause function regression for the auto-id derivation strategy.
  Stacked match decorators above a TWO-CLAUSE function definition. Auto-ids
  `:on_event_1` and `:on_event_2`. Both clauses dispatch correctly via
  `apply/3` + pattern-matching on captures: clause A matches `["100"]`,
  clause B matches anything else.
  """
  use Eclipse.Plugin, name: :test_plugin_reactive_multi_clause, deps: []

  oc_match({:line, ~r/health (\d+)/})
  oc_match({:line, ~r/mana (\d+)/})

  def on_event(["100"], _seg, _conn_pid, state) do
    target = Map.get(state, :target)
    if target, do: send(target, {:multi_clause_fired, :clause_a})
    {:ok, %{state | hits_a: state.hits_a + 1}}
  end

  def on_event([_other], _seg, _conn_pid, state) do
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
# STR-06 end-to-end client-direction expansion fixture.
# ---------------------------------------------------------------------------
# Demonstrates the positional-DSL client-direction expansion surface
# (`oc_match SPEC, :client, :replace, value`): a literal client command
# "kk" is replaced with "kick orc" before reaching the MUD server. The
# `:replace` flag accepts a literal value here; `do … end` block form is
# also available for capture-aware replacements.
defmodule Eclipse.TestPlugins.AliasReplacer do
  @moduledoc """
  STR-06 end-to-end client-direction fixture.

  `oc_match SPEC, :client, :replace, "kick orc"` registers a length-1
  client-direction chain on `:line` segments. When a client sends "kk\\n",
  the chain matches and the `:replace` effect rewrites `seg.raw_text` to "kick orc"
  before the segment is encoded and forwarded to the MUD via
  `:gen_tcp.send` on `state.server_socket`. Terminator preservation: the
  segment's `:terminator` field is preserved through Chain.run/2, so the
  encoded bytes round-trip the user's newline choice (`\\n` or `\\r\\n`).

  Used by `test/eclipse/plugin_test.exs` STR-06 describe block.
  """
  use Eclipse.Plugin, name: :alias_replacer, deps: []

  alias Eclipse.MatchContext

  oc_match({:line, ~r/^kk$/}, :client, :replace, "kick orc")
  def on_kk(%MatchContext{} = _ctx, _seg, _conn_pid, state), do: {:ok, state}
end

# ---------------------------------------------------------------------------
# :chain_cancelled default handle_info fixtures (Req. 10)
# ---------------------------------------------------------------------------
# Two fixtures exercising the clause ordering:
#
#   * `SilentChainCancel` — minimal `use Eclipse.Plugin` module with ZERO author
#     `handle_info` clauses. Pins the "silent absorption" acceptance: a plugin
#     that didn't opt in to chain_cancelled still receives the message without
#     crashing and without a `:logger` warning, because the macro injects a
#     default no-op `handle_info({:chain_cancelled, _id, _reason}, state)`
#     clause from `__before_compile__/1`.
#
#   * `ChainCancelObserver` — `use Eclipse.Plugin` module with an AUTHOR-defined
#     `handle_info({:chain_cancelled, :my_chain, :idle_timeout}, state)` clause
#     that forwards `:authored_match` to a configured `target` pid. Pins the
#     "author-clause-first" acceptance: the author's specific pattern matches
#     ahead of the macro's default no-op (because author clauses live in the
#     module body, which compiles BEFORE the `__before_compile__`-injected
#     defaults). Non-matching `:chain_cancelled` reasons (e.g. `:absolute_timeout`)
#     fall through to the macro default and are silently absorbed.

defmodule Eclipse.TestPlugin.SilentChainCancel do
  @moduledoc """
  Req. 10 — minimal `use Eclipse.Plugin` fixture with NO author
  `handle_info` clauses. Used to assert silent absorption of
  `{:chain_cancelled, _, _}` via the macro-injected default no-op.
  """
  use Eclipse.Plugin, name: :test_plugin_silent_chain_cancel, deps: []
end

defmodule Eclipse.TestPlugin.ChainCancelOn do
  @moduledoc """
  cancel_on declarative fixture.

  * `eclipse_init(target: pid)` stores the target pid in state so tests
    can `assert_receive` on observed cancellations / handler fires.
  * Two `oc_cancel_on {:line, ...}` declarations compose as OR (SPEC Req. 1).
  * The chain spans two `:line`-rooted steps with `reset_on_prompt: false`
    so the cursor genuinely lives across events (canonical long-running-
    chain shape). `idle_timeout: 60_000` is required because
    `reset_on_prompt: false` without ANY armed timer trips the
    "both timers disabled" CompileError at the macro layer; 60s is far
    outside the integration test slack window and so never fires during
    the tests.
  * `handle_info({:chain_cancelled, _, reason})` forwards
    `{:chain_cancelled_observed, reason}` to `state.target` for
    test-side observation.
  * `on_vortex/4` (the chain handler) forwards `:handler_fired` to
    `state.target` if it ever runs — tests can `refute_receive` on it
    to prove the handler did NOT fire on cancel paths.

  Optional supplemental fixture for declarative cancel_on integration
  tests; the canonical tests use the imperative `register_chain/1` test
  helper for finer control over cancel_on / timer values.
  """
  use Eclipse.Plugin, name: :test_plugin_chain_cancel_on, deps: []

  oc_cancel_on({:line, ~r/^You stop\.$/})
  oc_cancel_on({:line, ~r/^You are interrupted\.$/})

  oc_match(
    {:line, ~r/^You begin channeling Vortex\.$/, reset_on_prompt: false, idle_timeout: 60_000}
  )

  oc_then({:line, ~r/^Your channel of Vortex completes\.$/})

  def on_vortex(_ctx, _seg, _conn_pid, state) do
    if state[:target], do: send(state.target, :handler_fired)
    {:ok, state}
  end

  @impl GenServer
  def handle_info({:chain_cancelled, _id, reason}, state) do
    if state[:target], do: send(state.target, {:chain_cancelled_observed, reason})
    {:noreply, state}
  end

  @impl Eclipse.Plugin
  def eclipse_init(opts) do
    {:ok,
     %{
       __eclipse__: %{name: :test_plugin_chain_cancel_on, deps: []},
       target: Keyword.get(opts, :target)
     }}
  end
end

defmodule Eclipse.TestPlugin.ChainCancelObserver do
  @moduledoc """
  Req. 10 — `use Eclipse.Plugin` fixture with an author-defined
  `handle_info({:chain_cancelled, :my_chain, :idle_timeout}, state)`
  clause. Used to assert that author-defined `handle_info` clauses match
  AHEAD of the macro-injected default no-op (because the defaults inject
  from `__before_compile__/1` rather than `__using__/1`).
  """
  use Eclipse.Plugin, name: :test_plugin_chain_cancel_observer, deps: []

  @impl GenServer
  def handle_info({:chain_cancelled, :my_chain, :idle_timeout}, state) do
    # Use `state[:target]` (lenient) to match the project-wide convention
    # used by ChainCancelOn / ChainTimeout / ChainIdleTimeout.
    # `state.target` (strict) raises KeyError if state is constructed
    # directly without going through `eclipse_init/1`; lenient access
    # silently no-ops in that case, matching sibling fixtures.
    if target = state[:target], do: send(target, :authored_match)
    {:noreply, state}
  end

  @impl Eclipse.Plugin
  def eclipse_init(opts) do
    {:ok,
     %{
       __eclipse__: %{name: :test_plugin_chain_cancel_observer, deps: []},
       target: Keyword.get(opts, :target)
     }}
  end
end

defmodule Eclipse.TestPlugin.ChainTimeout do
  @moduledoc """
  Absolute-timeout declarative fixture (SPEC Req. 6).

  * `oc_match` declares a length-N chain with `timeout: 100` (absolute
    deadline) and `idle_timeout: :infinity` (idle disabled) so only the
    absolute timer is armed. `reset_on_prompt: false` keeps the cursor
    alive across prompts so the absolute timer fires deterministically.
  * `handle_info({:chain_cancelled, _, reason}, state)` forwards
    `{:chain_cancelled_observed, reason}` to `state.target` for test-side
    observation. Tests assert on `:absolute_timeout`.
  * The terminator pattern is constructed never to match (a sentinel
    phrase) so the cursor lives until the timer fires.

  Optional supplemental fixture for declarative timer integration tests;
  the canonical tests use the imperative `register_chain/1` test helper.
  """
  use Eclipse.Plugin, name: :test_plugin_chain_timeout, deps: []

  oc_match(
    {:line, ~r/^You begin meditation\.$/,
     reset_on_prompt: false, timeout: 100, idle_timeout: :infinity}
  )

  oc_then({:line, ~r/^Your meditation completes\.$/})

  def on_meditate(_ctx, _seg, _conn_pid, state) do
    if state[:target], do: send(state.target, :handler_fired)
    {:ok, state}
  end

  @impl GenServer
  def handle_info({:chain_cancelled, _id, reason}, state) do
    if state[:target], do: send(state.target, {:chain_cancelled_observed, reason})
    {:noreply, state}
  end

  @impl Eclipse.Plugin
  def eclipse_init(opts) do
    {:ok,
     %{
       __eclipse__: %{name: :test_plugin_chain_timeout, deps: []},
       target: Keyword.get(opts, :target)
     }}
  end
end

defmodule Eclipse.TestPlugin.ChainIdleTimeout do
  @moduledoc """
  Idle-timeout declarative fixture (SPEC Req. 7).

  * `oc_match` declares a length-N chain with `idle_timeout: 100` (re-
    armable per-frame deadline) and `reset_on_prompt: false` so the
    cursor lives across prompts and the idle timer fires deterministically
    when no advance occurs in 100ms.
  * `handle_info({:chain_cancelled, _, reason}, state)` forwards
    `{:chain_cancelled_observed, reason}` to `state.target`. Tests
    assert on `:idle_timeout`.

  Optional supplemental fixture for declarative timer integration tests;
  the canonical tests use the imperative `register_chain/1` test helper.
  """
  use Eclipse.Plugin, name: :test_plugin_chain_idle_timeout, deps: []

  oc_match({:line, ~r/^You begin channeling\.$/, reset_on_prompt: false, idle_timeout: 100})
  oc_then({:line, ~r/^Your channeling completes\.$/})

  def on_channel(_ctx, _seg, _conn_pid, state) do
    if state[:target], do: send(state.target, :handler_fired)
    {:ok, state}
  end

  @impl GenServer
  def handle_info({:chain_cancelled, _id, reason}, state) do
    if state[:target], do: send(state.target, {:chain_cancelled_observed, reason})
    {:noreply, state}
  end

  @impl Eclipse.Plugin
  def eclipse_init(opts) do
    {:ok,
     %{
       __eclipse__: %{name: :test_plugin_chain_idle_timeout, deps: []},
       target: Keyword.get(opts, :target)
     }}
  end
end

# ---------------------------------------------------------------------------
# oc_on_cancelled / oc_on_cancelled_default test fixtures.
#
# Three long-lived fixture modules for runtime dispatch tests. Each does
# `use Eclipse.Plugin`, stores `target: pid` in `eclipse_init`, and forwards
# discriminator atoms to `state[:target]` (lenient access). All length-N chains
# use `reset_on_prompt: false` + `idle_timeout: 60_000` so the cursor lives
# across events without triggering the "both timers disabled" CompileError.
#
#   * `OnCancelledLengthN` — per-def `oc_on_cancelled` with all three SPEC-locked
#     reasons. Exercises per-def precedence, var-name preservation, all three
#     reasons routing to their clause, and fallthrough.
#
#   * `OnCancelledDefaultPlugin` — module-level `oc_on_cancelled_default` on a
#     module with both a length-N chain AND a length-1 chain. Exercises the
#     module-default fallback and silent-skip for length-1.
#
#   * `OnCancelledMixed` — module-level default + per-def covering only
#     `:cancel_on`. Exercises the full precedence ladder: per-def clause fires
#     for `:cancel_on`; default fires for uncovered reasons.
# ---------------------------------------------------------------------------

defmodule Eclipse.TestPlugin.OnCancelledLengthN do
  @moduledoc """
  Per-def `oc_on_cancelled` fixture covering all three SPEC-locked reasons.

  * `oc_on_cancelled` block covers `:cancel_on`, `:idle_timeout`, and
    `:absolute_timeout` — one literal-atom clause per reason.
  * Length-N chain with `reset_on_prompt: false` + `idle_timeout: 60_000`
    (required for the cursor to live without the "both timers disabled"
    CompileError; 60s is well outside the test slack window).
  * Each handler clause sends a discriminator atom to `state[:target]`.
    Tests use `assert_receive :per_def_cancel_on, 100` etc.

  Runtime coverage: send `{:chain_cancelled, :on_begin_end, :cancel_on}` →
  `assert_receive :per_def_cancel_on`. Repeat for `:idle_timeout` and
  `:absolute_timeout`.

  Fallthrough: a separate inline fixture with ONLY `:cancel_on` covered
  sends `:idle_timeout` → `refute_receive`.
  """
  use Eclipse.Plugin, name: :test_plugin_on_cancelled_length_n, deps: []

  oc_on_cancelled do
    :cancel_on ->
      send_discriminator(state, :per_def_cancel_on)
      state

    :idle_timeout ->
      send_discriminator(state, :per_def_idle_timeout)
      state

    :absolute_timeout ->
      send_discriminator(state, :per_def_absolute_timeout)
      state
  end

  oc_match({:line, ~r/^begin$/, reset_on_prompt: false, idle_timeout: 60_000})
  oc_then({:line, ~r/^end$/})

  def on_begin_end(_ctx, _seg, _conn_pid, state), do: {:ok, state}

  @impl Eclipse.Plugin
  def eclipse_init(opts) do
    {:ok,
     %{
       __eclipse__: %{name: :test_plugin_on_cancelled_length_n, deps: []},
       target: Keyword.get(opts, :target)
     }}
  end

  defp send_discriminator(state, atom) do
    if t = state[:target], do: send(t, atom)
  end
end

defmodule Eclipse.TestPlugin.OnCancelledDefaultPlugin do
  @moduledoc """
  Module-level `oc_on_cancelled_default` fixture.

  * `oc_on_cancelled_default` covers all three reasons via a bound-variable
    wildcard `reason -> ...`, forwarding `{:default, reason}` to the target.
  * ONE length-N chain (`:on_lstart_lend`) — module default attaches to it.
  * ONE length-1 chain (`:on_once`) — module default is silently skipped;
    SPEC Req. 10 no-op absorbs `{:chain_cancelled, :on_once, _}`.

  Module-default coverage: send `{:chain_cancelled, :on_lstart_lend, :cancel_on}`
  → `assert_receive {:default, :cancel_on}`. Repeat for `:idle_timeout` and
  `:absolute_timeout`.

  Silent-skip: send `{:chain_cancelled, :on_once, :cancel_on}` →
  `refute_receive {:default, _}`.
  """
  use Eclipse.Plugin, name: :test_plugin_on_cancelled_default, deps: []

  oc_on_cancelled_default do
    reason ->
      send_discriminator(state, {:default, reason})
      state
  end

  oc_match({:line, ~r/^lstart$/, reset_on_prompt: false, idle_timeout: 60_000})
  oc_then({:line, ~r/^lend$/})

  def on_lstart_lend(_ctx, _seg, _conn_pid, state), do: {:ok, state}

  # Length-1 chain — proves silent-skip (module default does NOT attach).
  oc_match({:line, ~r/^once$/})

  def on_once(_ctx, _seg, _conn_pid, state), do: {:ok, state}

  @impl Eclipse.Plugin
  def eclipse_init(opts) do
    {:ok,
     %{
       __eclipse__: %{name: :test_plugin_on_cancelled_default, deps: []},
       target: Keyword.get(opts, :target)
     }}
  end

  defp send_discriminator(state, msg) do
    if t = state[:target], do: send(t, msg)
  end
end

defmodule Eclipse.TestPlugin.OnCancelledMixed do
  @moduledoc """
  Full precedence fixture (per-def + module-default).

  * `oc_on_cancelled_default` wildcard covers all three SPEC-locked reasons,
    forwarding `{:default, reason}` to the target.
  * Per-def `oc_on_cancelled` on the length-N chain covers ONLY `:cancel_on`,
    forwarding `:per_def_cancel_on` to the target.

  Precedence ladder for `{:chain_cancelled, :on_mstart_mend, reason}`:
    - `:cancel_on` → per-def clause fires → `:per_def_cancel_on`
    - `:idle_timeout` → per-def gap → module-default fires → `{:default, :idle_timeout}`
    - `:absolute_timeout` → per-def gap → module-default fires → `{:default, :absolute_timeout}`

  Per-def covered reason sends `:per_def_cancel_on` AND does NOT send
  `{:default, :cancel_on}`. Uncovered reasons send `{:default, reason}`.
  """
  use Eclipse.Plugin, name: :test_plugin_on_cancelled_mixed, deps: []

  oc_on_cancelled_default do
    reason ->
      send_discriminator(state, {:default, reason})
      state
  end

  oc_on_cancelled do
    :cancel_on ->
      send_discriminator(state, :per_def_cancel_on)
      state
  end

  oc_match({:line, ~r/^mstart$/, reset_on_prompt: false, idle_timeout: 60_000})
  oc_then({:line, ~r/^mend$/})

  def on_mstart_mend(_ctx, _seg, _conn_pid, state), do: {:ok, state}

  @impl Eclipse.Plugin
  def eclipse_init(opts) do
    {:ok,
     %{
       __eclipse__: %{name: :test_plugin_on_cancelled_mixed, deps: []},
       target: Keyword.get(opts, :target)
     }}
  end

  defp send_discriminator(state, msg) do
    if t = state[:target], do: send(t, msg)
  end
end

# ---------------------------------------------------------------------------
# Supervised-start helper for the plugin test sweep.
# Wraps Eclipse.PluginSupervisor.start_plugin/2 with a symmetric on_exit
# stop. Each test gets its own supervised plugin pid owning its ETS table;
# teardown runs through the deterministic heir/transfer flow.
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

# ---------------------------------------------------------------------------
# Events / timers / reload scaffold fixtures — Subscriber / TimerUser / Reloadable
# ---------------------------------------------------------------------------
# Bare scaffold modules used by the events_test.exs / timers_test.exs /
# reload_test.exs / oc_subscribe_test.exs / lifecycle_events_test.exs suite.
# Each declares state shape consistent with the existing TestPlugin.WithState
# convention (top-level `__eclipse__: %{name:, deps:}` map plus
# fixture-specific keys).
#
#   * Subscriber  — later extended to add `oc_subscribe(:test_topic)` plus a
#     matching `def on_test/2` clause that records payloads into
#     `:events_received`.
#   * TimerUser   — later extended to call `Eclipse.Timers.schedule_after/2`
#     and `schedule_every/2` from `eclipse_init/1`.
#   * Reloadable  — later extended with an `oc_match` chain plus an
#     `oc_subscribe` call to verify the reregister-on-reload behavior.
#     `:registered_at` lets reload_test.exs assert before/after divergence.

defmodule Eclipse.TestPlugin.Subscriber do
  @moduledoc """
  EVT-02 declarative subscribe fixture. Subscribes to `:test_topic` via the
  `oc_subscribe(:topic)` decorator and accumulates received payloads into
  `state.events_received` (newest-first). The handler returns `{:ok, state}`
  per the framework dispatch convention.
  """
  use Eclipse.Plugin, name: :test_subscriber, deps: []

  oc_subscribe(:test_topic)

  def on_test(payload, state) do
    {:ok, %{state | events_received: [payload | state.events_received]}}
  end

  @impl Eclipse.Plugin
  def eclipse_init(_opts) do
    {:ok,
     %{
       __eclipse__: %{name: :test_subscriber, deps: []},
       events_received: []
     }}
  end
end

defmodule Eclipse.TestPlugin.TimerUser do
  @moduledoc """
  Timer-user integration fixture. Calls `Eclipse.Timers.schedule_every/2`
  in `eclipse_init/1` so the plugin GS owns a recurring ref; the ref is
  recorded in state for tests that want to inspect it. On plugin stop /
  crash the GS `:DOWN` fires and Eclipse.Timers' caller-monitor sweep
  cancels the recurring ref, halting further ticks.

  Accepts a `:target` opt — when present, each tick is forwarded as
  `{:timer_user_tick, count}` to the target pid so tests can observe
  delivery.
  """
  use Eclipse.Plugin, name: :test_timer_user, deps: []

  @impl Eclipse.Plugin
  def eclipse_init(opts) do
    target = Keyword.get(opts, :target)
    ref = Eclipse.Timers.schedule_every(50, {:timer_user_tick, 0})

    {:ok,
     %{
       __eclipse__: %{name: :test_timer_user, deps: []},
       timer_refs: [ref],
       target: target
     }}
  end

  @impl GenServer
  def handle_info({:timer_user_tick, count}, state) do
    if t = state[:target], do: send(t, {:timer_user_tick, count})
    {:noreply, state}
  end
end

defmodule Eclipse.TestPlugin.Reloadable do
  @moduledoc """
  Reload-orchestration fixture. Declares one `oc_match` chain and one
  `oc_subscribe` subscription so reload tests can prove the
  restart-drops-state contract: both decorators re-register on the fresh
  GenServer because both wires thread through `eclipse_init/1`.

  The `oc_match` chain matches a sentinel `reload_marker` substring on
  server-direction lines and forwards `:reload_marker_fired` to the target
  pid (if any). The `oc_subscribe` declaration listens to
  `:test_reload_topic` and forwards `{:reload_topic_received, payload}` to
  the target pid so subscription re-registration after reload is
  observable.
  """
  use Eclipse.Plugin, name: :test_reloadable, deps: []

  oc_match({:line, ~r/reload_marker/})

  def on_reload_marker(_ctx, _seg, _conn_pid, state) do
    if t = state[:target], do: send(t, :reload_marker_fired)
    {:ok, state}
  end

  oc_subscribe(:test_reload_topic)

  def on_test_reload_topic(payload, state) do
    if t = state[:target], do: send(t, {:reload_topic_received, payload})
    {:ok, state}
  end

  @impl Eclipse.Plugin
  def eclipse_init(opts) do
    {:ok,
     %{
       __eclipse__: %{name: :test_reloadable, deps: []},
       version: 1,
       registered_at: System.monotonic_time(:millisecond),
       target: Keyword.get(opts, :target)
     }}
  end
end

# ---------------------------------------------------------------------------
# CommandQueue inject-observation helpers (CMB-01 / CMB-02)
# ---------------------------------------------------------------------------
#
# CommandQueue calls `ConnectionHandler.inject(conn_pid, seg)`, which is
# `send(conn_pid, {:inject, seg})`. No mock transport is needed — use the
# test process itself as `conn_pid`.
#
# Pattern for CMB-01 integration tests:
#
#   setup do
#     {:ok, q_pid} = start_supervised({Eclipse.Plugins.CommandQueue, []})
#     :ok
#   end
#
#   test "fires command on prompt", %{} do
#     Eclipse.Events.publish(:eclipse_connection_up, %{conn_pid: self()})
#     Eclipse.Plugins.CommandQueue.append(:eqbal, ["slash target"])
#     Eclipse.Events.publish(:eclipse_prompt, %{conn_pid: self(), prompt_text: ""})
#     assert_receive {:inject, %Eclipse.Segment{type: :line, source: :client, raw_text: text}}
#     assert text =~ ~r/queue eqbal/
#   end
#
# Pattern for direct state inspection:
#
#   state = :sys.get_state(q_pid)
#   assert state.queues[:eqbal].fsm == :sending
#
# The `conn_pid: self()` approach works because:
#   1. `on_connection_up` handler stores `conn_pid` in the GenServer state.
#   2. `process_all_ready/2` calls `fire_entry(conn_pid, ...)` for each READY
#      queue with entries.
#   3. `fire_entry` calls `ConnectionHandler.inject(conn_pid, seg)` which is
#      `send(conn_pid, {:inject, seg})`.
#   4. The test process's mailbox receives the `{:inject, seg}` message.
#
# For direct handler-call tests (no GenServer overhead), use:
#
#   {:ok, state} = CommandQueue.eclipse_init([])
#   state = %{state | conn_pid: self()}
#   {:ok, new_state} = CommandQueue.on_prompt(%{conn_pid: self(), prompt_text: ""}, state)
#   assert_received {:inject, %Eclipse.Segment{raw_text: text}}
#
# This approach is used in the active CMB-01 tests in command_queue_test.exs.
defmodule Eclipse.TestPlugins.QueueHelper do
  @moduledoc """
  Inject-observation helpers for CommandQueue tests.

  Provides utility functions for tests that verify CommandQueue behavior.
  The primary pattern — using `self()` as `conn_pid` — does not require
  any helper module, but this module documents the pattern and provides
  convenience functions for more complex integration scenarios.
  """

  @doc false
  def assert_injected_text(timeout \\ 100) do
    receive do
      {:inject, %Eclipse.Segment{raw_text: text}} -> text
    after
      timeout ->
        raise ExUnit.AssertionError,
          message: "Expected {:inject, seg} in mailbox but got none within #{timeout}ms"
    end
  end

  @doc false
  def drain_injected_texts do
    drain_injected_texts_acc([])
  end

  defp drain_injected_texts_acc(acc) do
    receive do
      {:inject, %Eclipse.Segment{raw_text: text}} ->
        drain_injected_texts_acc([text | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
