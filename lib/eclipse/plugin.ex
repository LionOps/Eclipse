defmodule Eclipse.Plugin do
  @moduledoc """
  Behaviour and `use` macro for Eclipse REACTIVE plugins (Phase 05.2 — Req. 8 + Req. 9).

  Per CONTEXT.md D-05: the 5.2 reactive plugin contract is `eclipse_init/1` +
  the declarative `@trigger` surface + per-trigger named arity-3 match handler
  functions. The Phase 5/5.1 per-line / per-command / per-GMCP callback surface
  is gone, along with the connection-lifecycle and custom-message hooks.
  Connection/MUD lifecycle hooks and custom-message routing are deferred to
  Phase 7 PubSub work.

  The middleware substrate lives in `Eclipse.Middleware` (Phase 05.2 Plan 03).
  Reactive plugins react to events; middleware mutate them in-path.

  ## Required callbacks

  - `eclipse_init/1` — initialize plugin state. Returns `{:ok, state}` or
    `{:stop, reason}`. Default implementation returns
    `{:ok, %{__eclipse__: %{name: name, deps: deps}}}`.
  - `start_link/1` — start the plugin as a GenServer registered in
    `Eclipse.PluginRegistry`. Default implementation provided by the macro.

  `terminate/2` is provided by the macro's GenServer wiring (it just logs
  shutdown). It is NOT a behaviour callback and NOT overridable — connection
  and shutdown lifecycle hooks land in Phase 7 as PubSub events. Plugins
  needing shutdown observation should subscribe to those events when they
  ship; do not take a dependency on `terminate/2` here.

  ## Declarative `@trigger` surface (Req. 8)

  Per CONTEXT.md `<specifics>` — co-located `@trigger` annotation directly
  above the handler function:

      defmodule MyMud.Plugin.Vitals do
        use Eclipse.Plugin, name: :vitals

        @trigger {:line, ~r/You have (\\d+)\\/(\\d+) health/}
        def on_health([hp, max], _segment, state) do
          {:ok, %{state | hp: String.to_integer(hp), max_hp: String.to_integer(max)}}
        end

        @trigger {:gmcp, "Char.Vitals"}
        def on_vitals(_, %Eclipse.Segment{body: body}, state) do
          {:ok, Map.merge(state, body)}
        end
      end

  The macro accepts two forms (D-08):
    * Tuple shorthand: `@trigger {source, pattern}` — defaults
      `effect: :none`, `id: nil` (auto-derived per D-13).
    * Keyword full form: `@trigger source: ..., pattern: ..., effect: ..., id: ...`.

  Per D-14: declarative `@trigger` ALWAYS implies `notify: self()` and is
  NOT overridable. Cross-plugin notification (rare) requires the imperative
  `Eclipse.Triggers.register/1` API which exposes the full `%Trigger{}`.

  ### Auto-id derivation (D-13)

  Single `@trigger` above a function: id = bare function-name atom
  (e.g. `:on_health`).

  Stacked `@trigger`s (D-11) above the same function: ids =
  `:<fun_name>_1`, `:<fun_name>_2`, ... in declaration order.

  REVIEW REVISION (locked at planning time per cross-AI review consensus):
  the macro derives auto-ids using a **counter-via-`Module.put_attribute`
  + `@on_definition` claim cursor**. When `@on_definition` fires for a
  `def`, the difference between the current `:trigger` accumulator size
  and the persistent `:eclipse_claimed_trigger_count` cursor is the number
  of @triggers stacked above this def. This degrades gracefully across
  multi-clause functions and complex guards (post-hoc
  `Module.definitions_in/2` analysis does NOT — only the FIRST clause
  claims, and subsequent clauses still dispatch correctly via `apply/3`
  + Elixir's pattern-matching).

  ### Conditional triggers (D-09)

  Triggers declared with `effect: :conditional` use the SAME handler
  function but with a different return shape:

      @trigger source: :line, pattern: ~r/take (\\d+) damage/, effect: :conditional
      def on_big_hit([dmg], _seg, state) do
        amt = String.to_integer(dmg)
        effect = if amt > div(state.max_hp, 2), do: :gag, else: :none
        {effect, state}
      end

  Conditional handlers are invoked synchronously in-path during match
  via `GenServer.call(plugin_pid, {:resolve_conditional, id, captures, seg})`
  by `Eclipse.Middleware.TriggerDispatcher` (Plan 05). They MUST return
  `{effect, new_state}` where `effect ∈ :none | :gag | {:replace, _}`.

  Non-conditional handlers (`:none | :gag | {:replace, _}` effects on
  the trigger) are invoked async via `send(notify, {:trigger_match, id,
  captures, seg})` and MUST return `{:ok, new_state}` (D-04).

  ### Compile-time validation (D-12, D-15)

  The macro's `__before_compile__/1` validates each `@trigger`:
    * Function below `@trigger` exists with arity 3 (captures, segment, state).
    * `source` is one of `:line | :prompt | :gmcp`.
    * `pattern` type matches source: `Regex.t()` for `:line | :prompt`;
      `binary()` for `:gmcp`.
    * `effect` keyword is one of `:none | :gag | {:replace, _} | :conditional`.
    * Duplicate ids within a module raise `CompileError` (D-15).

  ## Trigger-match dispatch routing

  The macro injects:
    * `handle_info({:trigger_match, id, captures, %Eclipse.Segment{} = seg}, state)`
      — routes async match notifications to `apply(__MODULE__, id, [captures, seg, state])`
      and expects `{:ok, new_state}`.
    * `handle_call({:resolve_conditional, id, captures, seg}, _from, state)`
      — routes conditional-trigger resolutions; expects `{effect, new_state}`
      with `effect ∈ :none | :gag | {:replace, _}`. Falls back to
      `{:none, state}` (fail open, mirrors D-22 dispatcher fallback) and
      `Logger.warning` on invalid return shapes.
    * `__eclipse_register_triggers__/0` — calls
      `Eclipse.Triggers.register/1` for each declared `@trigger`. Plan 05
      ships `Eclipse.Triggers.register/1`; until then this function
      compiles but the runtime call is guarded behind a
      `Process.whereis(Eclipse.Middleware.TriggerDispatcher)` check.

  `__eclipse_register_triggers__/0` is invoked from `init/1` AFTER
  `Registry.register(...)` so triggers go live only after the plugin is
  discoverable via `Eclipse.PluginRegistry`. This re-registration on
  restart is the Req. 8 contract.
  """

  # ---------------------------------------------------------------------------
  # Required callbacks
  # ---------------------------------------------------------------------------

  @doc """
  Initialize plugin state. Returns `{:ok, state}` or `{:stop, reason}`.

  Plugin authors override `eclipse_init/1` (not GenServer's `init/1`).
  The framework's injected `init/1` calls `eclipse_init/1` then registers
  the plugin in `Eclipse.PluginRegistry` and re-emits declarative
  `@trigger` registrations before returning.
  """
  @callback eclipse_init(opts :: keyword()) :: {:ok, state :: map()} | {:stop, reason :: term()}
  @callback start_link(opts :: keyword()) :: GenServer.on_start()

  # ---------------------------------------------------------------------------
  # `use Eclipse.Plugin` macro
  # ---------------------------------------------------------------------------

  defmacro __using__(opts) do
    quote do
      use GenServer
      @behaviour Eclipse.Plugin

      require Logger

      @eclipse_name Keyword.get(unquote(opts), :name) || __MODULE__
      @eclipse_deps Keyword.get(unquote(opts), :deps, [])

      # ------------------------------------------------------------------
      # @trigger accumulator + counter-via-Module.put_attribute cursor
      # (REVIEW REVISION — D-13 LOCKED counter strategy).
      # ------------------------------------------------------------------
      # `:trigger` accumulates each @trigger declaration in declaration order
      # (Elixir prepends to the list; we reverse in __before_compile__/1).
      #
      # `:eclipse_trigger_groups` records which def claimed how many trailing
      # @trigger entries. Group records: {def_name, def_arity, count}.
      #
      # `:eclipse_claimed_trigger_count` is a persistent cursor: "how many
      # trigger entries have already been claimed by previous defs". When
      # @on_definition fires, the difference between the current accumulator
      # size and this cursor is the pending count for the new def.
      #
      # @on_definition fires for EVERY def/defp. For multi-clause functions
      # only the FIRST clause sees `pending > 0` and claims the triggers;
      # subsequent clauses see `pending == 0` and do nothing — but still
      # dispatch correctly at runtime via apply/3 + pattern matching.
      Module.register_attribute(__MODULE__, :trigger, accumulate: true)
      Module.register_attribute(__MODULE__, :eclipse_trigger_groups, accumulate: true)
      Module.put_attribute(__MODULE__, :eclipse_claimed_trigger_count, 0)
      @on_definition Eclipse.Plugin
      @before_compile Eclipse.Plugin

      # ------------------------------------------------------------------
      # __eclipse_deps__/0 — called by PluginManager before starting the
      # process to inspect declared dependencies without instantiating it.
      # ------------------------------------------------------------------
      def __eclipse_deps__, do: @eclipse_deps

      # ------------------------------------------------------------------
      # __eclipse_table__/0 — injected ETS table name for this plugin (D-11).
      # Returns a stable atom derived from the module name:
      #   Eclipse.Mapper -> :eclipse_mapper
      #   Eclipse.Triage -> :eclipse_triage
      # String.to_atom/1 is safe here — input is the module name (compile-time
      # bounded set), not arbitrary user input.
      # ------------------------------------------------------------------
      def __eclipse_table__ do
        ("eclipse_" <> Eclipse.Config.module_to_config_key(__MODULE__))
        |> String.to_atom()
      end

      # ------------------------------------------------------------------
      # create_plugin_table/0 — framework helper for ETS-using plugins.
      # Creates the plugin's named ETS table with PluginManager automatically
      # set as heir.
      #
      # Phase 05.3 D-20 (WR-07) — heir contract honesty. The heir relationship
      # guarantees only that no other process can claim the table NAME during
      # the supervisor restart window — the data itself is destroyed and the
      # new plugin starts with an empty table. Specifically:
      #
      #   1. Plugin crashes; BEAM heir-transfers the table to PluginManager.
      #   2. PluginManager's :"ETS-TRANSFER" handler runs `:ets.delete(table)`
      #      (per plan_05.3-03 D-11 — narrowed rescue ArgumentError only).
      #   3. Supervisor restarts the plugin; init/1 calls create_plugin_table/0
      #      which creates a fresh empty table with the same name.
      #
      # If a plugin needs state durability across crashes:
      #   * snapshot to disk on terminate/2, OR
      #   * use an Agent (or a separate GenServer) outside the plugin's own
      #     process — that process's lifetime is decoupled from the plugin's
      #     supervisor tree and survives plugin crashes.
      #
      # Plugin authors call this in eclipse_init/1 instead of raw :ets.new/2.
      # If PluginManager is not running (e.g., unit tests), no heir is set.
      # ------------------------------------------------------------------
      def create_plugin_table do
        table = __eclipse_table__()

        # Phase 05.3 CR-01 fix — mirror the same drop coordination that
        # TriggerDispatcher uses (drop_old_then_create / D-08). When
        # PluginManager is alive it may own the table via an :"ETS-TRANSFER"
        # heir message that arrived after the plugin crashed. Whole-table
        # :ets.delete/1 requires the calling process to be the owning process;
        # calling it directly from the new plugin process raises :badarg when
        # PluginManager holds the ownership, which crashes the new plugin's
        # init/1 and triggers a restart-exhaustion loop. Route through
        # GenServer.call so the delete happens from PluginManager's process.
        case :ets.whereis(table) do
          :undefined ->
            :ok

          _tid ->
            case Process.whereis(Eclipse.PluginManager) do
              nil ->
                # No PluginManager (test mode / bootstrap): we own the table,
                # direct delete is legal.
                :ets.delete(table)

              pm_pid ->
                # Production path: PluginManager may own the table via heir
                # transfer. Synchronously coordinate so it deletes from its
                # own process.
                :ok = GenServer.call(pm_pid, {:drop_inherited_table, table})
            end
        end

        base_opts = [:named_table, :public, :set, {:read_concurrency, true}]

        opts =
          case Process.whereis(Eclipse.PluginManager) do
            nil -> base_opts
            pm_pid -> [{:heir, pm_pid, nil} | base_opts]
          end

        :ets.new(table, opts)
        :ok
      end

      # ------------------------------------------------------------------
      # __eclipse_config__/0 — returns the plugin's NimbleOptions schema keyword list.
      # Default returns []. Plugin authors who need configurable options define:
      #   @eclipse_config [mount: [type: :atom, default: :horse], ...]
      #   def __eclipse_config__, do: @eclipse_config
      # ------------------------------------------------------------------
      def __eclipse_config__, do: []

      # ------------------------------------------------------------------
      # start_link/1 — register via Eclipse.PluginRegistry on start.
      # Do NOT pass a :name option here. :via with {:via, Registry, ...}
      # requires a :unique registry, but Eclipse.PluginRegistry uses
      # :duplicate keys (for crash-restart safety — RESEARCH.md Pitfall 2).
      # Registration is done explicitly in init/1 via Registry.register.
      # ------------------------------------------------------------------
      @impl Eclipse.Plugin
      def start_link(opts) do
        GenServer.start_link(__MODULE__, opts)
      end

      # ------------------------------------------------------------------
      # Framework GenServer.init/1 — NOT overridable.
      # Calls eclipse_init/1 (which IS overridable), preserves the
      # __eclipse__.opts metadata (Pitfall 8), registers in PluginRegistry,
      # then re-emits declarative @trigger registrations (Req. 8 — survives
      # plugin restart).
      # ------------------------------------------------------------------

      # apply/3 indirection keeps the type as term() so the {:stop, reason}
      # branch in init/1 stays reachable for plugins whose eclipse_init/1
      # statically returns only {:ok, ...}.
      @spec __eclipse_call_init__(keyword()) :: {:ok, map()} | {:stop, term()}
      defp __eclipse_call_init__(opts), do: apply(__MODULE__, :eclipse_init, [opts])

      @impl GenServer
      def init(opts) do
        case __eclipse_call_init__(opts) do
          {:ok, state} ->
            state = Map.update(state, :__eclipse__, %{opts: opts}, &Map.put(&1, :opts, opts))

            if Process.whereis(Eclipse.PluginRegistry) do
              Registry.register(Eclipse.PluginRegistry, __MODULE__, __MODULE__)
            end

            # Re-emit declarative @trigger registrations (Req. 8).
            # function_exported? guard so plugins with zero @triggers
            # still compile/run cleanly (the macro injects the function
            # unconditionally, but the guard makes the contract explicit).
            if function_exported?(__MODULE__, :__eclipse_register_triggers__, 0) do
              __MODULE__.__eclipse_register_triggers__()
            end

            {:ok, state}

          {:stop, reason} ->
            {:stop, reason}
        end
      end

      # ------------------------------------------------------------------
      # Default eclipse_init/1 — overridable.
      # Builds __eclipse__ metadata state. The @spec ensures the type
      # checker treats both return branches in init/1 as reachable.
      # ------------------------------------------------------------------
      @spec eclipse_init(keyword()) :: {:ok, map()} | {:stop, term()}
      @impl Eclipse.Plugin
      def eclipse_init(_opts) do
        meta = %{name: @eclipse_name, deps: @eclipse_deps}
        {:ok, %{__eclipse__: meta}}
      end

      # ------------------------------------------------------------------
      # terminate/2 — provided by the macro; NOT a behaviour callback and
      # NOT overridable. Connection / shutdown lifecycle hooks land in
      # Phase 7 as PubSub events; plugins that need shutdown observation
      # subscribe to those events when they ship. Exposing terminate/2 as
      # overridable today would let plugins take a dependency on a callback
      # that Phase 7 will retract.
      # ------------------------------------------------------------------
      @impl GenServer
      def terminate(reason, _state) do
        Logger.info("Eclipse: #{__MODULE__} terminating — #{inspect(reason)}")
        :ok
      end

      # ------------------------------------------------------------------
      # handle_info({:trigger_match, id, captures, segment}, state) — D-10
      # Routes async match notifications from
      # Eclipse.Middleware.TriggerDispatcher (Plan 05) to the named handler
      # via apply/3. Expected return: {:ok, new_state} (D-04). Other shapes
      # log a warning and preserve state.
      # ------------------------------------------------------------------
      @impl GenServer
      def handle_info({:trigger_match, id, captures, %Eclipse.Segment{} = segment}, state) do
        case apply(__MODULE__, id, [captures, segment, state]) do
          {:ok, new_state} ->
            {:noreply, new_state}

          other ->
            Logger.warning(
              "#{__MODULE__}: trigger handler #{inspect(id)} returned " <>
                "#{inspect(other)} — state unchanged"
            )

            {:noreply, state}
        end
      end

      # Catch-all — preserves backward compatibility with stray messages
      # (timer fires, plugin-internal sends) without forcing every plugin
      # to define handle_info/2 explicitly.
      def handle_info(_msg, state), do: {:noreply, state}

      # ------------------------------------------------------------------
      # handle_call({:resolve_conditional, id, captures, seg}, _from, state) — D-09
      # Routes conditional-trigger resolutions from
      # Eclipse.Middleware.TriggerDispatcher (Plan 05) to the named handler
      # via apply/3. Expected return: {effect, new_state} where
      # effect ∈ :none | :gag | {:replace, _}. Invalid shapes fall back to
      # {:none, state} (mirrors D-22 fail-open) with a warning.
      # ------------------------------------------------------------------
      @impl GenServer
      def handle_call(
            {:resolve_conditional, id, captures, %Eclipse.Segment{} = seg},
            _from,
            state
          ) do
        case apply(__MODULE__, id, [captures, seg, state]) do
          {effect, new_state} when effect in [:none, :gag] ->
            {:reply, {effect, new_state}, new_state}

          {{:replace, _} = effect, new_state} ->
            {:reply, {effect, new_state}, new_state}

          other ->
            Logger.warning(
              "#{__MODULE__}: conditional handler #{inspect(id)} returned " <>
                "#{inspect(other)} — falling back to :none (D-22)"
            )

            {:reply, {:none, state}, state}
        end
      end

      # ------------------------------------------------------------------
      # defoverridable — plugin-overridable functions.
      # Phase 5/5.1 callback overrides are gone (per D-05 + Req. 9 trim).
      # __eclipse_config__/0 is overridable so plugins with a NimbleOptions
      # schema can return their captured @eclipse_config attribute.
      # __eclipse_table__/0 is overridable so plugins that name their ETS
      # tables non-derivedly can do so.
      # terminate/2 is NOT overridable — Phase 7 PubSub lifecycle work will
      # retract it; plugins must not take a dependency on it.
      # ------------------------------------------------------------------
      defoverridable eclipse_init: 1,
                     init: 1,
                     __eclipse_config__: 0,
                     __eclipse_table__: 0
    end
  end

  # ---------------------------------------------------------------------------
  # @on_definition callback (REVIEW REVISION — D-13 counter cursor strategy)
  #
  # Fires for every def/defp encountered during compilation. Computes the
  # number of @trigger entries pending (added since the last def claimed
  # any) by subtracting the persistent claim cursor from the current
  # accumulator size. Records a group {def_name, def_arity, pending} when
  # pending > 0, then advances the cursor.
  #
  # Multi-clause functions: only the FIRST clause sees pending > 0 because
  # subsequent clauses fire @on_definition after the cursor was already
  # advanced. The runtime dispatch via apply/3 + pattern matching reaches
  # all clauses correctly.
  # ---------------------------------------------------------------------------
  @doc false
  # Phase 05.3 D-19 (WR-06) — restrict the cursor-claim clause to `kind == :def`.
  # A user who annotates @trigger above a defp now passes through the no-op
  # clause below; the @before_compile pass then raises the existing
  # "orphaned trigger" CompileError with a clarifying note that @trigger
  # must annotate a public arity-3 def. Previously kind in [:def, :defp]
  # claimed the trigger as id == :defp_name and validate_handler_arities!/2
  # (which walks Module.definitions_in(env.module, :def) — public defs only)
  # reported "function not found" — masking the real diagnosis.
  def __on_definition__(env, :def, name, args, _guards, _body) do
    triggers = Module.get_attribute(env.module, :trigger) || []
    total_now = length(triggers)
    claimed = Module.get_attribute(env.module, :eclipse_claimed_trigger_count) || 0
    pending = total_now - claimed

    if pending > 0 do
      Module.put_attribute(
        env.module,
        :eclipse_trigger_groups,
        {name, length(args), pending}
      )

      Module.put_attribute(env.module, :eclipse_claimed_trigger_count, total_now)
    end

    :ok
  end

  def __on_definition__(_env, _kind, _name, _args, _guards, _body), do: :ok

  # ---------------------------------------------------------------------------
  # @before_compile callback — validate, derive ids, inject
  # __eclipse_register_triggers__/0.
  #
  # Pitfall 1: read @trigger HERE (after the module body has been processed),
  # not inside __using__/1's quote (where it would be empty).
  # ---------------------------------------------------------------------------
  @doc false
  defmacro __before_compile__(env) do
    # Module.get_attribute returns the accumulated list in REVERSE declaration
    # order (Elixir prepends to accumulators). Reverse to declaration order.
    raw_triggers = (Module.get_attribute(env.module, :trigger) || []) |> Enum.reverse()

    raw_groups =
      (Module.get_attribute(env.module, :eclipse_trigger_groups) || []) |> Enum.reverse()

    # Stage 1: normalize tuple-shorthand vs keyword form (also runs D-12
    # validation on source/pattern/effect at this point).
    normalized = Enum.map(raw_triggers, &normalize_one!(&1, env))

    # Stage 2: assign auto-ids per D-13 using groups (counter cursor strategy).
    # Each entry now also carries :handler_fn — the actual function name to
    # apply at dispatch time. For single triggers, :id == :handler_fn ==
    # def_name. For stacked triggers, :id is :"<def_name>_<i>" (unique per
    # registration) and :handler_fn is :<def_name> (the underlying user
    # function — multi-clause discrimination happens via pattern matching
    # on captures inside the user's def).
    with_ids = assign_ids_via_groups!(normalized, raw_groups, env)

    # Stage 3: D-15 (uniqueness) and D-12 (handler arity) validation.
    # The arity check runs against :handler_fn (the actual function), not
    # the auto-derived id.
    validate_uniqueness!(env, with_ids)
    validate_handler_arities!(env, with_ids)

    # Stage 3.5: for stacked triggers (id != handler_fn), generate
    # delegating functions :"<id>"/3 that forward to <handler_fn>/3.
    # This keeps the runtime dispatch shape — apply(__MODULE__, id, [...]) —
    # working without storing an id-to-function map at runtime.
    delegate_defs =
      with_ids
      |> Enum.filter(fn t -> t.id != t.handler_fn end)
      |> Enum.map(fn t ->
        id = t.id
        fn_name = t.handler_fn

        quote do
          @doc false
          def unquote(id)(captures, segment, state) do
            unquote(fn_name)(captures, segment, state)
          end
        end
      end)

    # Stage 4: build the runtime registration helper.
    #
    # Plan 05 shipped `Eclipse.Triggers.register/1` + the `%Eclipse.Trigger{}`
    # struct. The call is still guarded behind
    # `Process.whereis(Eclipse.Middleware.TriggerDispatcher)` so plugins load
    # cleanly in unit tests where the dispatcher isn't supervised; in
    # production the supervisor starts TriggerDispatcher before plugins
    # so the guard passes.
    register_calls =
      Enum.map(with_ids, fn t ->
        quote do
          if Process.whereis(Eclipse.Middleware.TriggerDispatcher) do
            Eclipse.Triggers.register(%Eclipse.Trigger{
              id: unquote(t.id),
              source: unquote(t.source),
              pattern: unquote(Macro.escape(t.pattern)),
              effect: unquote(Macro.escape(t.effect)),
              notify: self(),
              owner: self()
            })
          end
        end
      end)

    quote do
      unquote_splicing(delegate_defs)

      def __eclipse_register_triggers__ do
        unquote_splicing(register_calls)
        :ok
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers — private to Eclipse.Plugin module (NOT injected into users).
  # ---------------------------------------------------------------------------

  # D-12 validation + tuple-shorthand normalization.
  @doc false
  defp normalize_one!({source, pattern}, env) when source in [:line, :prompt] do
    unless is_struct(pattern, Regex) do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "@trigger source #{inspect(source)} requires a Regex pattern; got: #{inspect(pattern)}"
    end

    %{source: source, pattern: pattern, effect: :none, id: nil}
  end

  defp normalize_one!({:gmcp, pattern}, _env) when is_binary(pattern) do
    %{source: :gmcp, pattern: pattern, effect: :none, id: nil}
  end

  defp normalize_one!({:gmcp, pattern}, env) do
    raise CompileError,
      file: env.file,
      line: env.line,
      description: "@trigger :gmcp source requires a binary pattern; got: #{inspect(pattern)}"
  end

  defp normalize_one!({source, pattern}, env) do
    raise CompileError,
      file: env.file,
      line: env.line,
      description:
        "@trigger source must be :line | :prompt | :gmcp — got: #{inspect(source)} " <>
          "with pattern #{inspect(pattern)}"
  end

  defp normalize_one!(kw, env) when is_list(kw) do
    source = Keyword.fetch!(kw, :source)
    pattern = Keyword.fetch!(kw, :pattern)
    effect = Keyword.get(kw, :effect, :none)
    id = Keyword.get(kw, :id, nil)

    unless source in [:line, :prompt, :gmcp] do
      raise CompileError,
        file: env.file,
        line: env.line,
        description: "@trigger :source must be :line | :prompt | :gmcp — got #{inspect(source)}"
    end

    case {source, pattern} do
      {s, %Regex{}} when s in [:line, :prompt] ->
        :ok

      {:gmcp, b} when is_binary(b) ->
        :ok

      _ ->
        raise CompileError,
          file: env.file,
          line: env.line,
          description:
            "@trigger pattern must be a Regex for :line/:prompt or a binary for :gmcp — " <>
              "got source #{inspect(source)} with pattern #{inspect(pattern)}"
    end

    unless effect == :none or effect == :gag or effect == :conditional or
             match?({:replace, _}, effect) do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "@trigger :effect must be :none | :gag | {:replace, _} | :conditional — " <>
            "got #{inspect(effect)}"
    end

    # D-14: ignore any user-supplied notify: in declarative form (always self()).
    %{source: source, pattern: pattern, effect: effect, id: id}
  end

  # REVIEW REVISION — D-13 LOCKED COUNTER STRATEGY (assigner).
  # Walks the normalized trigger list IN DECLARATION ORDER paired against the
  # eclipse_trigger_groups list (also in declaration order). For each group
  # {def_name, def_arity, count}:
  #   - Take the next `count` triggers from the head of normalized list.
  #   - If count == 1: assign id = def_name UNLESS user provided :id in
  #     keyword form (manual :id takes precedence; D-15 catches collisions).
  #   - If count > 1: assign id = :"<def_name>_<i>" for i in 1..count, in
  #     declaration order. Manual :id from keyword form takes precedence
  #     for that specific entry but raises if it collides (D-15).
  defp assign_ids_via_groups!(normalized, groups, env) do
    assign_ids_via_groups!(normalized, groups, env, [])
  end

  defp assign_ids_via_groups!([], _groups, _env, acc), do: Enum.reverse(acc)

  defp assign_ids_via_groups!(triggers, [], env, _acc) when triggers != [] do
    raise CompileError,
      file: env.file,
      line: env.line,
      description:
        "@trigger declared without a following def in #{inspect(env.module)}; " <>
          "#{length(triggers)} trigger(s) orphaned — " <>
          "@trigger must annotate a public arity-3 def (defp is not supported)"
  end

  defp assign_ids_via_groups!(triggers, [{def_name, _arity, 1} | rest_groups], env, acc) do
    [t | rest_t] = triggers
    id = t.id || def_name
    enriched = t |> Map.put(:id, id) |> Map.put(:handler_fn, def_name)
    assign_ids_via_groups!(rest_t, rest_groups, env, [enriched | acc])
  end

  defp assign_ids_via_groups!(triggers, [{def_name, _arity, count} | rest_groups], env, acc)
       when count > 1 do
    {claimed, rest_t} = Enum.split(triggers, count)

    claimed_with_ids =
      claimed
      |> Enum.with_index(1)
      |> Enum.map(fn {t, i} ->
        id = t.id || :"#{def_name}_#{i}"
        t |> Map.put(:id, id) |> Map.put(:handler_fn, def_name)
      end)

    assign_ids_via_groups!(rest_t, rest_groups, env, Enum.reverse(claimed_with_ids) ++ acc)
  end

  # D-12 — function exists with arity 3. Validation runs against the
  # handler_fn (the actual user-defined function below the @trigger), not
  # the auto-derived id. For stacked triggers the id may be :on_health_1
  # but the function is :on_health/3.
  defp validate_handler_arities!(env, records) do
    defs = Module.definitions_in(env.module, :def)

    Enum.each(records, fn r ->
      handler = Map.get(r, :handler_fn) || r.id

      if handler && {handler, 3} not in defs do
        raise CompileError,
          file: env.file,
          line: env.line,
          description:
            "@trigger expects an arity-3 handler function `#{handler}/3` " <>
              "(captures, segment, state); not found in #{inspect(env.module)}"
      end
    end)
  end

  # D-15 — duplicate id within a module = compile error.
  defp validate_uniqueness!(env, records) do
    ids = records |> Enum.map(& &1.id) |> Enum.reject(&is_nil/1)
    dupes = ids -- Enum.uniq(ids)

    if dupes != [] do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "@trigger duplicate id(s) in #{inspect(env.module)}: " <>
            "#{inspect(Enum.uniq(dupes))} (D-15)"
    end
  end
end
