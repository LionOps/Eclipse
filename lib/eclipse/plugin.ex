defmodule Eclipse.Plugin do
  @moduledoc """
  Behaviour and `use` macro for Eclipse REACTIVE plugins (Phase 06 — decorator
  suite supersedes the 05.2 `@trigger` surface; the Phase 6 amendment retires
  the `effect:` / `direction:` keyword forms and `@eclipse_alias` in favor of
  POSITIONAL ATOM FLAGS on `oc_match` / `oc_then` / `oc_then_maybe`).

  Reactive plugins react to events; middleware mutate them in-path. The middleware
  substrate lives in `Eclipse.Middleware`.

  ## Required callbacks

  - `eclipse_init/1` — initialize plugin state. Returns `{:ok, state}` or
    `{:stop, reason}`. Default implementation returns
    `{:ok, %{__eclipse__: %{name: name, deps: deps}}}`.
  - `start_link/1` — start the plugin as a GenServer registered in
    `Eclipse.PluginRegistry`. Default implementation provided by the macro.

  `terminate/2` is provided by the macro's GenServer wiring (it just logs
  shutdown). It is NOT a behaviour callback and NOT overridable — connection
  and shutdown lifecycle hooks land in Phase 7 as PubSub events.

  ## Declarative `oc_match` / `oc_then` / `oc_then_maybe` / `@pattern` surface (Phase 06)

  Phase 06 supersedes the 5.2 `@trigger` decorator. `oc_match` is the canonical
  single-step authoring surface; `oc_then` and `oc_then_maybe` stack to build
  multi-step chains. Direction, effect, and replace value are POSITIONAL ATOM
  FLAGS — the earlier keyword forms (`effect:`, `direction:`, `@eclipse_alias`)
  were removed during the Phase 6 amendment. The `oc_` prefix follows the
  project convention for Eclipse DSL macros that risk shadowing Kernel (e.g.
  `Kernel.then/2`); plugin authors retain unqualified access to those Kernel
  functions inside `use Eclipse.Plugin` modules.

      defmodule MyMud.Plugin.Combat do
        use Eclipse.Plugin, name: :combat

        @pattern target: ~r/[A-Za-z]+/

        # Length-1 chain (replaces single @trigger)
        oc_match {:line, ~r/^You see (?&target) here\\.$/}
        def on_see(_captures, _seg, _conn_pid, state), do: {:ok, state}

        # Gag spam — positional :gag flag
        oc_match {:line, ~r/^spam$/}, :gag
        def on_spam(_captures, _seg, _conn_pid, state), do: {:ok, state}

        # Replace with literal — positional :replace + value
        oc_match {:line, ~r/^step back into your body\\.$/}, :replace, "WELCOME BACK"
        def on_welcome(_captures, _seg, _conn_pid, state), do: {:ok, state}

        # Replace with do-block — captures/seg bound via var!()
        oc_match {:line, ~r/^x: (?<x>\\d+)$/}, :replace do
          "result: \#{var!(captures)[:x]}"
        end
        def on_x(_captures, _seg, _conn_pid, state), do: {:ok, state}

        # Client-direction alias — replaces the retired @eclipse_alias
        oc_match {:line, ~r/^kk$/}, :client, :replace, "kick orc"
        def on_kk(_captures, _seg, _conn_pid, state), do: {:ok, state}

        # Length-3 chain — handler fires once on completion. Multi-step chains
        # only support :none (default) and :conditional effects.
        oc_match {:line, ~r/^You begin to attack\\.$/}
        oc_then {:line, ~r/^You hit (?&target) for \\d+ damage\\.$/}
        oc_then {:line, ~r/^(?&target) collapses to the ground\\.$/}
        def on_kill(_ctx, _seg, _conn_pid, state), do: {:ok, state}
      end

  ### Decorator surface (positional flags on bare macros)

  `oc_match`, `oc_then`, and `oc_then_maybe` are **bare macros** imported from
  `Eclipse.Plugin` — they capture `__CALLER__.line` at write-time so the
  compile-time pipeline can reconstruct cross-kind interleaving (e.g.
  `oc_match → oc_then_maybe → oc_then` declaration order is preserved).

  `@pattern` remains a module attribute (`accumulate: true`) — `@pattern`
  declarations are unordered (a per-module name → regex registry consumed
  at `__before_compile__` time).

  ### Decorator forms

      oc_match      SPEC [, :server | :client] [, :gag | :replace | :conditional] [, VALUE | do BODY end]
      oc_then       SPEC [, :conditional]
      oc_then_maybe SPEC

  Where `SPEC` is `{source, pattern}` or `{source, pattern, opts}` —
  `opts` is a keyword list of SPEC modifiers (`repeating:`, `multimatch:`,
  `id:`, `reset_on_prompt:`, `as:`, `context:`). Direction and effect have
  been **promoted** out of `opts` to positional flags.

  Compile-time accepts:

    * `oc_match {:line, ~r/.../}` — defaults direction `:server`, effect `:none`.
    * `oc_match {:line, ~r/.../}, :gag` — positional `:gag`.
    * `oc_match {:line, ~r/.../}, :replace, "static"` — `:replace` with literal.
    * `oc_match {:line, ~r/.../}, :replace do BODY end` — `:replace` with
      do-block; `var!(captures)` and `var!(seg)` are hygiene-relaxed bindings
      inside `BODY` (use `var!(captures)` / `var!(seg)`).
    * `oc_match {:line, ~r/.../}, :conditional` — handler must be arity-3.
    * `oc_match {:line, ~r/.../}, :client` — direction override.
    * `oc_match {:line, ~r/.../}, :client, :replace, "kick orc"` — direction
      first, then effect.
    * `oc_match {:line, ~r/.../}, :client, :gag` — gag on client direction.
    * `oc_match {:line, ~r/.../}, :client, :replace do BODY end` — combined.
    * `oc_then SPEC` and `oc_then SPEC, :conditional` are the only valid
      `oc_then` shapes.
    * `oc_then_maybe SPEC` accepts no positional flags.

  Compile-time errors (CompileError):

    * `:gag` or `:replace` on `oc_then` / `oc_then_maybe` (length-1 only).
    * `:replace` with both literal value AND do-block.
    * `:replace` with neither value nor do-block.
    * `:client` flag on `oc_then` / `oc_then_maybe` (D-05 chains
      direction-uniform via root).
    * Handler arity mismatch: 3 for `:conditional`, 4 otherwise.
    * `@eclipse_alias` use → CompileError pointing at `oc_match {…}, :client, …`.

  ### Auto-id derivation

  Single chain per def: id = bare function-name atom (e.g. `:on_see`).
  Multiple chains per def: ids = `:<fun_name>_1`, `:<fun_name>_2`, ... in
  declaration order.

  ### Conditional triggers

  Triggers declared with `:conditional` use the SAME handler function but
  run synchronously inside `Eclipse.Middleware.TriggerDispatcher`'s
  `apply_effect` path via `GenServer.call(plugin_pid, {:resolve_conditional,
  id, captures, seg})`. Their handler signature stays at arity-3
  `(captures, seg, state)` — `conn_pid` is NOT threaded because conditional
  resolvers run in the dispatcher's closure with no need for connection
  identity.

  Non-conditional handlers receive arity-4 `(captures, seg, conn_pid, state)`
  via async `send(notify, {:trigger_match, id, captures, seg, conn_pid})`.

  ### Compile-time validation

  The macro's `__before_compile__/1` validates:
    * Function below each chain exists with the expected arity (4 for
      non-conditional; 3 for conditional).
    * `source` is one of `:line | :prompt | :gmcp`.
    * `pattern` type matches source: `Regex.t()` for `:line | :prompt`;
      `binary()` for `:gmcp`.
    * Effect declared ONLY on the terminator step (Req. 4).
    * `:gag` and `:replace` are length-1 only — multi-step chains may
      only declare `:none` or `:conditional` (the only line that could be
      gagged/replaced is the terminator, which on a multi-step chain isn't
      the line a downstream consumer sees in isolation).
    * Duplicate ids within a module raise CompileError.
    * `@pattern` keys are atoms; sources have no modifiers and no named groups.
    * Cyclic `@pattern` references raise CompileError after 8 substitution
      iterations.

  ### Prompt boundary as implicit terminator (Phase 6.x)

  For `:line`/`:prompt`-rooted chains the default `reset_on_prompt: true`
  is **prompt-as-flush**: when a `:prompt` segment arrives and the chain
  has accumulated at least one frame, the handler fires with the
  `%MatchContext{}` collected so far, then the cursor clears. This makes
  the prompt the natural terminator for ad-hoc listings whose row count
  is unknown ahead of time:

      oc_match {:line, ~r/^Active racial abilities:$/}
      oc_then  {:line, ~r/^#(\\d+): (?<name>.+)$/, repeating: true, multimatch: [:name]}
      def on_abilities(%MatchContext{merged: %{name: names}}, _seg, _conn_pid, state) do
        # `names` accumulated from every matching row; flushed on the next prompt.
      end

  Effect application is suppressed on prompt-flush (the declared effect
  belongs to the terminator step that didn't match; the prompt segment is
  unrelated to the chain's content and passes through unchanged).
  `:conditional` chains never flush on prompt — they require the
  synchronous resolver path that prompt-boundary fire can't provide.

  Chains that must span prompts (e.g. long-running channeled actions where
  the player's HP/mana ticker fires between the start and completion lines)
  opt out with `reset_on_prompt: false`:

      oc_match {:line, ~r/^You begin channeling Vortex\\.$/, reset_on_prompt: false}
      oc_then  {:line, ~r/^Your channel of Vortex completes\\.$/}
      def on_vortex(_ctx, _seg, _conn_pid, state), do: {:ok, state}

  ### Trailing `oc_then_maybe` (M-6, restated)

  Trailing optional steps (`oc_then_maybe`) at the tail of a chain rely on the
  prompt-flush above to fire when only the required prefix matches:

      oc_match      {:line, ~r/^You begin to attack\\.$/}
      oc_then       {:line, ~r/^You hit (?&target) for \\d+ damage\\.$/}
      oc_then_maybe {:line, ~r/^(?&target) collapses to the ground\\.$/}
      def on_kill(_ctx, _seg, _conn_pid, state), do: {:ok, state}

  Sequence outcomes:
    * Attack → hit → collapse → prompt: chain fires at `collapse` (terminator
      match), prompt-flush no-ops (cursor already cleared).
    * Attack → hit → prompt: chain fires at the prompt-flush with two frames
      (the `oc_then_maybe` step's absence is implicit).
    * Attack → prompt (interrupted before the `hit`): chain fires at the
      prompt-flush with one frame (just the `oc_match` root). If you want to
      ignore short sequences, pattern-match on `frames` length in the
      handler.

  ## Trigger-match dispatch routing

  The macro injects:
    * `handle_info({:trigger_match, id, captures, %Eclipse.Segment{} = seg, conn_pid}, state)`
      — routes async match notifications via
      `apply(__MODULE__, id, [captures, seg, conn_pid, state])` (arity-4).
      Expects `{:ok, new_state}`.
    * `handle_call({:resolve_conditional, id, ctx, seg}, _from, state)`
      — arity-3 dispatch. Routes conditional-trigger resolutions; `ctx`
      is a `%Eclipse.MatchContext{}` (uniform with the rest of the Phase 6
      handler surface). Expects `{effect, new_state}` with
      `effect ∈ :none | :gag | {:replace, _}`. Falls back to
      `{:none, state}` (fail open) on invalid shapes. `conn_pid` is NOT
      threaded into conditional resolvers (WARNING dim 7).
    * `__eclipse_register_chains__/0` — calls
      `Eclipse.Triggers.register_chain/1` for each declared chain.
  """

  # ---------------------------------------------------------------------------
  # Required callbacks
  # ---------------------------------------------------------------------------

  @callback eclipse_init(opts :: keyword()) :: {:ok, state :: map()} | {:stop, reason :: term()}
  @callback start_link(opts :: keyword()) :: GenServer.on_start()

  # ---------------------------------------------------------------------------
  # Bare-macro decorators — POSITIONAL FLAG SURFACE (Phase 6 amendment).
  #
  # Implementation strategy: explicit per-arity defmacro clauses (1-4) per kind.
  # The arity-overload form was chosen over a single variadic catch-all because:
  #   1. Pattern-matching on positional atom flags is more readable and gives
  #      the user better arity-mismatch errors than a runtime arg-shape parser.
  #   2. Do-block detection is via the standard `[do: block]` keyword tail
  #      that Elixir injects as the trailing positional arg — a single arity
  #      bump captures both the no-do and do-block forms.
  #
  # Each kind's macros emit a `Module.put_attribute/3` call into the per-kind
  # accumulator with payload `{spec_value, flags_keyword_list, line}`. The
  # `flags_keyword_list` may carry a `:replace_closure_ast` AST element when
  # the user wrote `:replace, value` or `:replace do BODY end` — that AST is
  # spliced (NOT escaped) into the runtime register call by `__before_compile__`.
  # ---------------------------------------------------------------------------

  @valid_match_flags [:gag, :conditional, :client, :server]
  @valid_then_flags [:conditional]

  # IN-01 (260511-rh4) — single source of truth for the "only valid on
  # length-1 chains" error phrase. The phrase is asserted by regex anchor
  # in test/eclipse/pattern_macro_test.exs (4+ tests) AND mirrored in the
  # runtime `:effect_requires_length_1` error atom (validation.ex). Keep
  # all four raise sites referencing this attribute so a future rewording
  # propagates atomically.
  @length_1_only_error_phrase "only valid on length-1 chains"

  # Phase 6.1 Plan 02 — single-source error phrases. Each anchor is matched
  # by ≥1 test regex in pattern_macro_test.exs; keep all raise sites
  # referencing these attributes so a future rewording propagates
  # atomically.
  @cancel_on_length_n_required_phrase "cancel_on requires length-N chain"
  @cancel_on_spec_opts_forbidden_phrase "cancel_on takes no spec-opts; effects belong on a separate length-1 chain"
  # NOTE: stored without backticks around `timeout:` / `idle_timeout:` to keep
  # the test regex anchor simple (~r/timeout: requires length-N chain/).
  @timeout_length_n_required_phrase "timeout: requires length-N chain"
  @idle_timeout_length_n_required_phrase "idle_timeout: requires length-N chain"
  @timer_value_invalid_phrase "must be a positive integer or :infinity"
  @both_timers_disabled_phrase "opting out of prompt-flush requires at least one armed timer"
  @unknown_spec_opt_phrase "unknown spec-opt"

  # Phase 6.1 Plan 02 — spec-opt key whitelist for `oc_match` / `oc_then` /
  # `oc_then_maybe`. Any key NOT in this list raises CompileError via
  # `validate_spec_opt_keys!/2` (called from `normalize_tuple_step!/6`).
  # `:repeating`, `:multimatch`, `:context` are step-level modifiers;
  # `:id`, `:as`, `:reset_on_prompt`, `:timeout`, `:idle_timeout` are
  # chain-root metadata when used on the FIRST step (validate_chain!/2
  # enforces the chain-root-only semantic). Phase 6.2 will extend this
  # whitelist when it lands; no pre-reservation needed per project
  # no-back-compat rule (memory: project_no_backcompat_milestone_1.md).
  @allowed_spec_opt_keys [
    :repeating,
    :multimatch,
    :context,
    :id,
    :as,
    :reset_on_prompt,
    :timeout,
    :idle_timeout,
    # Phase 6.2 Req 5 — chain-root-only; non-first-step occurrences are
    # accepted by the whitelist but silently ignored (mirrors reset_on_prompt /
    # timeout / idle_timeout precedent from Phase 6.1).
    :enabled
  ]

  # -------------------------------- oc_match ----------------------------------

  @doc """
  Declare a chain root step (positional-flag surface). See `Eclipse.Plugin`
  @moduledoc for forms.
  """
  defmacro oc_match(spec) do
    emit_decorator(:eclipse_match, spec, [direction: :server], __CALLER__.line)
  end

  defmacro oc_match(spec, flag1) when is_atom(flag1) do
    flags = parse_match_flag_arity2(flag1, __CALLER__)
    emit_decorator(:eclipse_match, spec, flags, __CALLER__.line)
  end

  defmacro oc_match(_spec, other) do
    raise CompileError,
      file: __CALLER__.file,
      line: __CALLER__.line,
      description:
        "oc_match second positional arg must be one of " <>
          "#{inspect(@valid_match_flags)}; got #{Macro.to_string(other)}"
  end

  defmacro oc_match(spec, :replace, [{:do, block}]) do
    flags = [
      direction: :server,
      effect_kind: :replace,
      replace_closure_ast: replace_closure(block)
    ]

    emit_decorator(:eclipse_match, spec, flags, __CALLER__.line)
  end

  defmacro oc_match(spec, :replace, value) do
    flags = [
      direction: :server,
      effect_kind: :replace,
      replace_closure_ast: literal_replace_closure(value)
    ]

    emit_decorator(:eclipse_match, spec, flags, __CALLER__.line)
  end

  defmacro oc_match(spec, direction, flag2)
           when direction in [:server, :client] and flag2 in [:gag, :conditional] do
    flags = [direction: direction, effect_kind: flag2]
    emit_decorator(:eclipse_match, spec, flags, __CALLER__.line)
  end

  defmacro oc_match(_spec, direction, :replace) when direction in [:server, :client] do
    raise CompileError,
      file: __CALLER__.file,
      line: __CALLER__.line,
      description:
        ":replace requires a literal value or `do BODY end` block " <>
          "(e.g. `oc_match SPEC, :replace, \"value\"` or `oc_match SPEC, :replace do ... end`)"
  end

  defmacro oc_match(_spec, flag1, flag2) do
    raise CompileError,
      file: __CALLER__.file,
      line: __CALLER__.line,
      description:
        "oc_match flags #{inspect(flag1)}, #{inspect(flag2)} are invalid. " <>
          "Valid arity-3 forms: " <>
          "`oc_match SPEC, :replace, value`, " <>
          "`oc_match SPEC, :replace do BODY end`, " <>
          "`oc_match SPEC, :client | :server, :gag | :conditional`."
  end

  # LO-02 — the prior arity-5 `oc_match` defmacro that error-raised on
  # `<spec>, <flag>, :replace, <value>, [do: ...]` was unreachable: the
  # `oc_match` import list only includes arities 1..4 (see __using__/1
  # below), so user plugins can never write a 5-arg form that would
  # dispatch here. The arity-4 clauses below catch every reachable
  # `:replace + do-block` combination via the `[{:do, _} | _]` list shape
  # in the 4th position. Removed.

  defmacro oc_match(_spec, _direction, :replace, [{:do, _block}, _ | _]) do
    raise CompileError,
      file: __CALLER__.file,
      line: __CALLER__.line,
      description: ":replace cannot have both a `do BODY end` block and a literal value."
  end

  defmacro oc_match(_spec, :replace, _value, [{:do, _block}]) do
    raise CompileError,
      file: __CALLER__.file,
      line: __CALLER__.line,
      description:
        ":replace cannot have both a literal value and a `do BODY end` block. " <>
          "Pick one."
  end

  defmacro oc_match(spec, direction, :replace, [{:do, block}])
           when direction in [:server, :client] do
    flags = [
      direction: direction,
      effect_kind: :replace,
      replace_closure_ast: replace_closure(block)
    ]

    emit_decorator(:eclipse_match, spec, flags, __CALLER__.line)
  end

  defmacro oc_match(spec, direction, :replace, value) when direction in [:server, :client] do
    flags = [
      direction: direction,
      effect_kind: :replace,
      replace_closure_ast: literal_replace_closure(value)
    ]

    emit_decorator(:eclipse_match, spec, flags, __CALLER__.line)
  end

  defmacro oc_match(_spec, _flag1, _flag2, _flag3) do
    raise CompileError,
      file: __CALLER__.file,
      line: __CALLER__.line,
      description:
        "oc_match arity-4 form must be `oc_match SPEC, :client | :server, :replace, VALUE | do BODY end`"
  end

  # -------------------------------- oc_then -----------------------------------

  @doc """
  Declare a required chain step (must follow an `oc_match` / `oc_then` /
  `oc_then_maybe` in the same chain).
  """
  defmacro oc_then(spec) do
    emit_decorator(:eclipse_then, spec, [], __CALLER__.line)
  end

  defmacro oc_then(spec, :conditional) do
    emit_decorator(:eclipse_then, spec, [effect_kind: :conditional], __CALLER__.line)
  end

  defmacro oc_then(_spec, flag) when flag in [:gag, :replace] do
    raise CompileError,
      file: __CALLER__.file,
      line: __CALLER__.line,
      description:
        "#{inspect(flag)} is #{@length_1_only_error_phrase}; " <>
          "`oc_then` cannot declare #{inspect(flag)}."
  end

  defmacro oc_then(_spec, :client) do
    raise CompileError,
      file: __CALLER__.file,
      line: __CALLER__.line,
      description:
        ":client is not valid on `oc_then` — chain direction is uniform via the " <>
          "root `oc_match` step (D-05). Set direction on the root `oc_match`."
  end

  defmacro oc_then(_spec, flag) do
    raise CompileError,
      file: __CALLER__.file,
      line: __CALLER__.line,
      description:
        "oc_then second positional arg must be #{inspect(@valid_then_flags)}; " <>
          "got #{inspect(flag)}"
  end

  defmacro oc_then(_spec, :replace, _value) do
    raise CompileError,
      file: __CALLER__.file,
      line: __CALLER__.line,
      description:
        ":replace (literal value or `do BODY end` block) is " <>
          "#{@length_1_only_error_phrase}; `oc_then` cannot declare :replace. " <>
          "Move the :replace effect to the root `oc_match` step or split the chain."
  end

  defmacro oc_then(_spec, _flag, _value) do
    raise CompileError,
      file: __CALLER__.file,
      line: __CALLER__.line,
      description:
        "oc_then accepts at most one positional flag (#{inspect(@valid_then_flags)}); " <>
          "got 2 extra args."
  end

  # ----------------------------- oc_then_maybe --------------------------------

  @doc """
  Declare an optional chain step (M-1 3-case state machine).
  """
  defmacro oc_then_maybe(spec) do
    emit_decorator(:eclipse_then_maybe, spec, [], __CALLER__.line)
  end

  defmacro oc_then_maybe(_spec, flag) when flag in [:gag, :replace] do
    raise CompileError,
      file: __CALLER__.file,
      line: __CALLER__.line,
      description:
        "#{inspect(flag)} is #{@length_1_only_error_phrase}; " <>
          "`oc_then_maybe` cannot declare #{inspect(flag)}."
  end

  defmacro oc_then_maybe(_spec, :client) do
    raise CompileError,
      file: __CALLER__.file,
      line: __CALLER__.line,
      description:
        ":client is not valid on `oc_then_maybe` — chain direction is uniform via " <>
          "the root `oc_match` step (D-05). Set direction on the root `oc_match`."
  end

  defmacro oc_then_maybe(_spec, flag) do
    raise CompileError,
      file: __CALLER__.file,
      line: __CALLER__.line,
      description: "oc_then_maybe accepts no positional flags; got #{inspect(flag)}"
  end

  # -------------------------------- cancel_on ---------------------------------

  # Phase 6.1 — cancel_on accumulator parallel to :eclipse_match/:eclipse_then/
  # :eclipse_then_maybe (D-05). cancel_on declarations attach to the
  # nearest-below def's chain as chain-level metadata (NOT as in-chain steps).
  # cancel_on is FORBIDDEN on length-1 chains (SPEC Req. 2 / D-05) —
  # validate_chain!/2 enforces this at compile time. spec-opts are FORBIDDEN
  # on cancel_on (SPEC Req. 1) — declaring them is unambiguous user error,
  # so the arity-2/arity-3 forms always raise CompileError.

  @doc """
  Declare a chain-level cancel pattern. The cursor is cancelled if any
  cancel_on pattern matches a frame between cursor-write and terminator
  match. cancel_on inherits direction from the chain root and accepts
  NO positional flags or spec-opts.

  cancel_on requires a length-N (multi-step) chain — declaring it on a
  length-1 chain raises `CompileError`. Multiple cancel_on lines on the
  same chain compose as OR (any match cancels).

  Spec-opts (`as:`, `reset_on_prompt:`, etc.) belong on the chain's root
  `oc_match` or on a separate length-1 chain for cancel-line side
  effects — `cancel_on` itself takes only `{source, pattern}`.
  """
  defmacro cancel_on(spec) do
    emit_decorator(:eclipse_cancel_on, spec, [], __CALLER__.line)
  end

  defmacro cancel_on(_spec, _flag_or_opts) do
    raise CompileError,
      file: __CALLER__.file,
      line: __CALLER__.line,
      description:
        "#{@cancel_on_spec_opts_forbidden_phrase}; declare a separate length-1 chain " <>
          "for cancel-line side-effects"
  end

  defmacro cancel_on(_spec, _flag, _value) do
    raise CompileError,
      file: __CALLER__.file,
      line: __CALLER__.line,
      description:
        "#{@cancel_on_spec_opts_forbidden_phrase}; declare a separate length-1 chain " <>
          "for cancel-line side-effects"
  end

  # ----------------------------- helpers --------------------------------------

  # Translate the arity-2 single positional flag into a flags keyword list.
  defp parse_match_flag_arity2(:gag, _caller), do: [direction: :server, effect_kind: :gag]

  defp parse_match_flag_arity2(:conditional, _caller),
    do: [direction: :server, effect_kind: :conditional]

  defp parse_match_flag_arity2(:client, _caller), do: [direction: :client]
  defp parse_match_flag_arity2(:server, _caller), do: [direction: :server]

  defp parse_match_flag_arity2(:replace, caller) do
    raise CompileError,
      file: caller.file,
      line: caller.line,
      description:
        ":replace requires a literal value or `do BODY end` block " <>
          "(e.g. `oc_match SPEC, :replace, \"value\"` or `oc_match SPEC, :replace do ... end`)"
  end

  # Phase 6.2 Req 10 — reject :gag_once and :replace_once at the positional
  # flag surface. These are runtime-only effects; the declarative spec-opt form
  # has no sensible semantics for "fire once then revert" because that requires
  # runtime state. Clause placed BEFORE the catchall so the friendly message
  # beats the generic "unknown flag" fallthrough.
  defp parse_match_flag_arity2(flag, caller) when flag in [:gag_once, :replace_once] do
    arity =
      case flag do
        :gag_once -> "1,2"
        :replace_once -> "2,3"
      end

    raise CompileError,
      file: caller.file,
      line: caller.line,
      description:
        "#{inspect(flag)} is a runtime-only effect; use " <>
          "`Eclipse.Triggers.#{flag}/#{arity}` at runtime instead. " <>
          "Declarative one-shot effects are not supported because " <>
          "'fire once then revert' only has meaning relative to a runtime state change."
  end

  defp parse_match_flag_arity2(other, caller) do
    raise CompileError,
      file: caller.file,
      line: caller.line,
      description:
        "oc_match positional flag #{inspect(other)} is invalid. Valid: " <>
          "#{inspect(@valid_match_flags)}"
  end

  # Build a `fn var!(captures), var!(seg) -> BODY end` AST. The `var!` calls
  # bypass macro hygiene so the user's body's `var!(captures)` / `var!(seg)`
  # references resolve to the closure's parameters.
  defp replace_closure(block) do
    quote do
      fn var!(captures), var!(seg) ->
        _ = var!(captures)
        _ = var!(seg)
        unquote(block)
      end
    end
  end

  # Literal-value form: closure ignores captures/seg and returns the literal
  # verbatim. The `value` here is an AST node (the macro receives ASTs for
  # binary literals, integer literals, etc., but the AST evaluates to the
  # literal at runtime — so the closure body is just `unquote(value)`).
  defp literal_replace_closure(value) do
    quote do
      fn _captures, _seg -> unquote(value) end
    end
  end

  # Emit the Module.put_attribute call that pushes the decorator entry into
  # the per-kind accumulator. Entry shape: {spec_value, flags_kwlist, line}.
  # `flags_kwlist` may carry a `:replace_closure_ast` AST element which is
  # transported as data through Module.put_attribute (AST is just nested
  # tuples/lists/atoms — round-trips losslessly via Macro.escape).
  defp emit_decorator(accumulator, spec, flags, line) do
    quote do
      Module.put_attribute(
        __MODULE__,
        unquote(accumulator),
        {unquote(spec), unquote(Macro.escape(flags)), unquote(line)}
      )
    end
  end

  # ---------------------------------------------------------------------------
  # `use Eclipse.Plugin` macro
  # ---------------------------------------------------------------------------

  defmacro __using__(opts) do
    quote do
      use GenServer
      @behaviour Eclipse.Plugin

      require Logger

      # Import the bare-macro decorators so the user can write
      # `oc_match {...}` / `oc_then {...}` / `oc_then_maybe {...}` directly
      # with the full positional-flag surface (Phase 6 amendment). The `oc_`
      # prefix follows the project convention for Eclipse DSL macros that
      # would otherwise shadow Kernel functions (e.g. `Kernel.then/2`);
      # because the prefix sidesteps the collision, plugin authors retain
      # unqualified access to `Kernel.then/2` and friends.
      import Eclipse.Plugin,
        only: [
          oc_match: 1,
          oc_match: 2,
          oc_match: 3,
          oc_match: 4,
          oc_then: 1,
          oc_then: 2,
          oc_then: 3,
          oc_then_maybe: 1,
          oc_then_maybe: 2,
          # Phase 6.1 — cancel_on accumulator parallel to :eclipse_match/
          # :eclipse_then/:eclipse_then_maybe (D-05). Arities 2 and 3 are
          # importable so user typos hit the friendly CompileError path
          # ("cancel_on takes no spec-opts") instead of "no such import".
          cancel_on: 1,
          cancel_on: 2,
          cancel_on: 3
        ]

      @eclipse_name Keyword.get(unquote(opts), :name) || __MODULE__
      @eclipse_deps Keyword.get(unquote(opts), :deps, [])

      # ------------------------------------------------------------------
      # Phase 06 decorator accumulators (REVIEWS H-1 line-metadata mechanic).
      # `:eclipse_alias` accumulator was REMOVED in the Phase 6 amendment —
      # alias use case is folded into `oc_match SPEC, :client, ...`.
      # `__on_definition__/6` now raises CompileError on `@eclipse_alias` use.
      # ------------------------------------------------------------------
      # `:eclipse_match` / `:eclipse_then` / `:eclipse_then_maybe` accumulate
      # `{spec_value, flags_kwlist, line}` triples written by the bare-macro
      # decorators above. `:pattern` is a plain module attribute — it has
      # no within-chain ordering requirement.
      # `:eclipse_decorator_groups` records `{def_name, def_arity, def_line}`
      # per def that has pending decorators above it (used by
      # `__before_compile__/1` to partition decorators into chains).
      # `:eclipse_decorator_claimed` is the per-kind claim cursor map.
      Module.register_attribute(__MODULE__, :eclipse_match, accumulate: true)
      Module.register_attribute(__MODULE__, :eclipse_then, accumulate: true)
      Module.register_attribute(__MODULE__, :eclipse_then_maybe, accumulate: true)
      # Phase 6.1 — cancel_on accumulator parallel to :eclipse_match/
      # :eclipse_then/:eclipse_then_maybe (D-05).
      Module.register_attribute(__MODULE__, :eclipse_cancel_on, accumulate: true)
      Module.register_attribute(__MODULE__, :pattern, accumulate: true)
      Module.register_attribute(__MODULE__, :eclipse_decorator_groups, accumulate: true)

      # Phase 6.1 D-02 — set by `__on_definition__/6` when the user defines a
      # `handle_info/2` or `handle_call/3` clause in the module body.
      # `__before_compile__/1` reads these flags to decide between
      # `defoverridable + def` (replace `use GenServer` default) and bare
      # `def` (append additional clauses in source order after user's).
      Module.put_attribute(__MODULE__, :eclipse_user_defined_handle_info, false)
      Module.put_attribute(__MODULE__, :eclipse_user_defined_handle_call, false)

      Module.put_attribute(__MODULE__, :eclipse_decorator_claimed, %{
        eclipse_match: 0,
        eclipse_then: 0,
        eclipse_then_maybe: 0,
        # Phase 6.1 — cancel_on accumulator parallel to :eclipse_match/
        # :eclipse_then/:eclipse_then_maybe (D-05).
        eclipse_cancel_on: 0
      })

      @on_definition Eclipse.Plugin
      @before_compile Eclipse.Plugin

      # ------------------------------------------------------------------
      # __eclipse_deps__/0 — called by PluginManager before starting the
      # process to inspect declared dependencies without instantiating it.
      # ------------------------------------------------------------------
      def __eclipse_deps__, do: @eclipse_deps

      # ------------------------------------------------------------------
      # __eclipse_table__/0 — injected ETS table name for this plugin.
      # ------------------------------------------------------------------
      def __eclipse_table__ do
        ("eclipse_" <> Eclipse.Config.module_to_config_key(__MODULE__))
        |> String.to_atom()
      end

      # ------------------------------------------------------------------
      # create_plugin_table/0 — framework helper for ETS-using plugins.
      # ------------------------------------------------------------------
      def create_plugin_table do
        table = __eclipse_table__()

        case :ets.whereis(table) do
          :undefined ->
            :ok

          _tid ->
            case Process.whereis(Eclipse.PluginManager) do
              nil ->
                :ets.delete(table)

              pm_pid ->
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
      # __eclipse_config__/0 — returns the plugin's NimbleOptions schema.
      # ------------------------------------------------------------------
      def __eclipse_config__, do: []

      # ------------------------------------------------------------------
      # start_link/1 — register via Eclipse.PluginRegistry on start.
      # ------------------------------------------------------------------
      @impl Eclipse.Plugin
      def start_link(opts) do
        GenServer.start_link(__MODULE__, opts)
      end

      # ------------------------------------------------------------------
      # Framework GenServer.init/1 — NOT overridable.
      # ------------------------------------------------------------------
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

            # Re-emit declarative chain registrations (Req. 8).
            if function_exported?(__MODULE__, :__eclipse_register_chains__, 0) do
              __MODULE__.__eclipse_register_chains__()
            end

            {:ok, state}

          {:stop, reason} ->
            {:stop, reason}
        end
      end

      # ------------------------------------------------------------------
      # Default eclipse_init/1 — overridable.
      # ------------------------------------------------------------------
      @spec eclipse_init(keyword()) :: {:ok, map()} | {:stop, term()}
      @impl Eclipse.Plugin
      def eclipse_init(_opts) do
        meta = %{name: @eclipse_name, deps: @eclipse_deps}
        {:ok, %{__eclipse__: meta}}
      end

      # ------------------------------------------------------------------
      # terminate/2 — provided by the macro; NOT overridable.
      # ------------------------------------------------------------------
      @impl GenServer
      def terminate(reason, _state) do
        Logger.info("Eclipse: #{__MODULE__} terminating — #{inspect(reason)}")
        :ok
      end

      # ------------------------------------------------------------------
      # handle_info / handle_call default clauses (D-09 trigger_match router,
      # SPEC Req. 10 :chain_cancelled no-op, catch-all, :resolve_conditional
      # resolver) are NO LONGER injected from `__using__/1` — they are
      # appended at module end via `__before_compile__/1` (Phase 6.1 D-02).
      # This re-ordering lets author-defined `handle_info`/`handle_call`
      # clauses in the plugin module body match AHEAD of the framework
      # defaults: prior to D-02 they were silently shadowed because Elixir
      # matches `def`-clause heads in source order, and `__using__/1`-
      # injected clauses appeared at the TOP of the user's module.
      # ------------------------------------------------------------------

      # ------------------------------------------------------------------
      # defoverridable — plugin-overridable functions.
      # ------------------------------------------------------------------
      defoverridable eclipse_init: 1,
                     init: 1,
                     __eclipse_config__: 0,
                     __eclipse_table__: 0
    end
  end

  # ---------------------------------------------------------------------------
  # @on_definition callback (Phase 06).
  #
  # Three responsibilities:
  #   1. @trigger removal: raise CompileError if the user wrote @trigger above
  #      this def (Phase 6 Req. 9).
  #   2. @eclipse_alias removal: raise CompileError if the user wrote
  #      @eclipse_alias above this def — point at `oc_match {…}, :client, …`.
  #   3. Decorator-group bookkeeping: claim pending entries across all 3
  #      per-kind accumulators (eclipse_match, eclipse_then, eclipse_then_maybe)
  #      and record a `{def_name, arity, def_line}` group entry. This lets
  #      `__before_compile__/1` partition decorators into chains by def line
  #      boundaries.
  # ---------------------------------------------------------------------------
  @doc false
  def __on_definition__(env, :def, name, args, _guards, _body) do
    # Phase 6 Req. 9 — @trigger has been removed.
    case Module.get_attribute(env.module, :trigger) do
      nil ->
        :ok

      _ ->
        raise CompileError,
          file: env.file,
          line: env.line,
          description:
            "@trigger has been removed in Phase 6. Use oc_match {source, pattern} or " <>
              "oc_match SPEC, [:server | :client], [:gag | :replace | :conditional], [VALUE | do BODY end] " <>
              "instead. See `lib/eclipse/plugin.ex` @moduledoc."
    end

    # @eclipse_alias has been removed (Phase 6 amendment).
    case Module.get_attribute(env.module, :eclipse_alias) do
      nil ->
        :ok

      _ ->
        raise CompileError,
          file: env.file,
          line: env.line,
          description:
            "@eclipse_alias has been removed. " <>
              "Use `oc_match SPEC, :client, :replace, \"value\"` (or `:client, :gag`) " <>
              "instead. See `lib/eclipse/plugin.ex` @moduledoc."
    end

    # Phase 6.1 D-02 — track whether the user defined any `handle_info/2` or
    # `handle_call/3` clauses in the module body. `__before_compile__/1`
    # consults these flags to decide whether to re-declare those callbacks
    # `defoverridable` (no user def → replace `use GenServer` default) or
    # to simply append additional clauses (user def → source-order match).
    arity = length(args)

    cond do
      name == :handle_info and arity == 2 ->
        Module.put_attribute(env.module, :eclipse_user_defined_handle_info, true)

      name == :handle_call and arity == 3 ->
        Module.put_attribute(env.module, :eclipse_user_defined_handle_call, true)

      true ->
        :ok
    end

    # Per-kind claim cursors. Each accumulator's pending slice is what was
    # added since the last def claimed.
    # Phase 6.1 — cancel_on accumulator parallel to :eclipse_match/
    # :eclipse_then/:eclipse_then_maybe (D-05).
    claimed =
      Module.get_attribute(env.module, :eclipse_decorator_claimed) ||
        %{eclipse_match: 0, eclipse_then: 0, eclipse_then_maybe: 0, eclipse_cancel_on: 0}

    raw_match = Module.get_attribute(env.module, :eclipse_match) || []
    raw_then = Module.get_attribute(env.module, :eclipse_then) || []
    raw_then_maybe = Module.get_attribute(env.module, :eclipse_then_maybe) || []
    raw_cancel_on = Module.get_attribute(env.module, :eclipse_cancel_on) || []

    new_match_count = length(raw_match)
    new_then_count = length(raw_then)
    new_then_maybe_count = length(raw_then_maybe)
    new_cancel_on_count = length(raw_cancel_on)

    pending =
      new_match_count - claimed.eclipse_match +
        (new_then_count - claimed.eclipse_then) +
        (new_then_maybe_count - claimed.eclipse_then_maybe) +
        (new_cancel_on_count - claimed.eclipse_cancel_on)

    if pending > 0 do
      Module.put_attribute(
        env.module,
        :eclipse_decorator_groups,
        {name, length(args), env.line}
      )

      Module.put_attribute(env.module, :eclipse_decorator_claimed, %{
        eclipse_match: new_match_count,
        eclipse_then: new_then_count,
        eclipse_then_maybe: new_then_maybe_count,
        eclipse_cancel_on: new_cancel_on_count
      })
    end

    :ok
  end

  def __on_definition__(_env, _kind, _name, _args, _guards, _body), do: :ok

  # ---------------------------------------------------------------------------
  # @before_compile callback — Phase 06 chain materialization.
  # ---------------------------------------------------------------------------
  @doc false
  defmacro __before_compile__(env) do
    pattern_registry = build_pattern_registry!(env.module, env)

    # Per-kind accumulators carry {spec_value, flags_kwlist, line} triples.
    # The :eclipse_alias accumulator was retired in the Phase 6 amendment —
    # alias use case is folded into `match SPEC, :client, ...`.
    raw_match = Enum.reverse(Module.get_attribute(env.module, :eclipse_match) || [])
    raw_then = Enum.reverse(Module.get_attribute(env.module, :eclipse_then) || [])
    raw_then_maybe = Enum.reverse(Module.get_attribute(env.module, :eclipse_then_maybe) || [])
    # Phase 6.1 — cancel_on accumulator parallel to :eclipse_match/
    # :eclipse_then/:eclipse_then_maybe (D-05). Read here so Stage 2.5 below
    # (Task 4a's `group_cancel_on_by_chain!/3`) can partition entries by
    # def-line range. cancel_on entries are NOT added to `tagged` — they are
    # chain-level metadata, not in-chain steps.
    raw_cancel_on = Enum.reverse(Module.get_attribute(env.module, :eclipse_cancel_on) || [])

    raw_groups = Enum.reverse(Module.get_attribute(env.module, :eclipse_decorator_groups) || [])

    # Stage 1: flatten per-kind triples into one list, tag with kind, and sort
    # by line. The bare-macro line capture gives each
    # oc_match/oc_then/oc_then_maybe its actual write-site line so within-group
    # cross-kind interleaving (oc_match → oc_then_maybe → oc_then) is
    # reconstructed correctly.
    tagged =
      Enum.map(raw_match, fn {spec, flags, line} -> {:match, spec, flags, line} end) ++
        Enum.map(raw_then, fn {spec, flags, line} -> {:then, spec, flags, line} end) ++
        Enum.map(raw_then_maybe, fn {spec, flags, line} ->
          {:then_maybe, spec, flags, line}
        end)

    sorted_tagged = Enum.sort_by(tagged, fn {_kind, _spec, _flags, line} -> line end)

    # Stage 2: partition the sorted decorator list into per-def chain groups by
    # walking the def-line markers. Each chain owns the entries whose lines are
    # >= prev_def_line and < this def_line.
    chain_groups = build_chain_groups!(env, raw_groups, sorted_tagged)

    # Stage 2.5: Phase 6.1 — partition cancel_on entries by chain using the
    # SAME def-line walk used in Stage 2 (build_chain_groups!) and attach the
    # resulting per-def cancel_on list to each chain. cancel_on entries are
    # chain-level metadata (NOT in-chain steps), so they get their own
    # grouping path. For defs with multiple chains (multiple oc_match groups
    # under one def), every cancel_on declared between the previous def's
    # boundary and this def's boundary attaches to ALL chains of this def —
    # the multi-chain-per-def case is rare and the cancel-pattern semantics
    # naturally apply per-chain at runtime (each chain has its own cursor).
    cancel_on_by_def = group_cancel_on_by_def!(raw_groups, raw_cancel_on)

    # IN-01 — surface orphan `cancel_on` declarations at compile time.
    # `cancel_on` is grouped by the def-line walk in
    # group_cancel_on_by_def!/2 — entries are attached to a def_name even
    # if that def has no `oc_match` chain root. attach_cancel_on_to_chains
    # then silently drops orphans (the def_name is not in chain_groups, so
    # no chain ever sees the entries). Raise a CompileError instead of
    # silently dropping — silently-dropped cancel_on is an unusual
    # authoring mistake but the silence makes the misconfiguration hard
    # to diagnose.
    chain_def_names = MapSet.new(chain_groups, & &1.def_name)

    orphan_defs =
      for {def_name, entries} <- cancel_on_by_def,
          entries != [],
          def_name not in chain_def_names,
          do: def_name

    if orphan_defs != [] do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "`cancel_on` declared above #{inspect(orphan_defs)} but no `oc_match` chain root " <>
            "is attached to that def in #{inspect(env.module)}. `cancel_on` is chain-level " <>
            "metadata and requires at least one `oc_match` on the same def to bind to."
    end

    chain_groups = attach_cancel_on_to_chains(chain_groups, cancel_on_by_def)

    # Stage 3: substitute (?&name) per pattern_registry; recompile regexes.
    chain_groups = Enum.map(chain_groups, &substitute_patterns!(&1, pattern_registry, env))
    # Also substitute (?&name) inside cancel_on patterns (Phase 6.1) and
    # recompile regexes the same way Stage 3 does for in-chain steps.
    chain_groups =
      Enum.map(chain_groups, &substitute_cancel_on_patterns!(&1, pattern_registry, env))

    # Stage 3.5 (Task 2 amendment): assign step names. First step → :match;
    # subsequent → `:<kind>_<n>` (n is 1-based count of that kind in the
    # chain so far). Honors `as:` overrides set in build_step!. Must run
    # BEFORE validate_chain! so the duplicate-step-name check sees final
    # step_name values.
    chain_groups = Enum.map(chain_groups, &assign_step_names!/1)

    # Stage 4: validate per-chain (effect-on-terminator, root kind, pattern
    # types, duplicate step names).
    chain_groups = Enum.map(chain_groups, &validate_chain!(&1, env))

    # Stage 5: assign chain ids (single chain per def → bare def_name; multiple
    # chains per def → :"<def_name>_<n>").
    chain_groups = assign_chain_ids!(chain_groups, env)

    # Stage 6: validate handler arity (4 for non-conditional; 3 for conditional).
    validate_handler_arities!(env, chain_groups)
    validate_uniqueness!(env, chain_groups)

    # Stage 7: emit delegate defs (id ≠ handler_fn) + __eclipse_register_chains__/0.
    delegate_defs = build_delegate_defs(chain_groups)
    register_calls = build_register_calls(chain_groups)

    # D-02 — for each callback we inject, check whether the user's module body
    # ALREADY defined it. The `use GenServer` injection marks
    # `handle_info/2` and `handle_call/3` as overridable; whether a user def
    # consumed that overridable-ness changes how we must inject our defaults.
    #
    # If the user DID NOT define the callback: the `use GenServer` default is
    # still in place AND still overridable, so we must call
    # `defoverridable callback: arity` before our `def` head to REPLACE the
    # GenServer default (Elixir's `__before_compile__` injection does not
    # auto-consume the `use GenServer` overridable-state). Our injected
    # clauses then become the sole definitions.
    #
    # If the user DID define the callback: the user's def already consumed
    # the GenServer default. Our `def` heads then APPEND additional clauses
    # in source order AFTER the user's — exactly what D-02 requires for the
    # author-clause-first acceptance.
    #
    # `Module.defines?/3` cannot distinguish user defs from the `use GenServer`
    # default (both return `true`). We use sentinel attributes set by
    # `__on_definition__/6` instead — see :eclipse_user_defined_handle_info /
    # :eclipse_user_defined_handle_call.
    user_defined_handle_info? =
      Module.get_attribute(env.module, :eclipse_user_defined_handle_info) == true

    user_defined_handle_call? =
      Module.get_attribute(env.module, :eclipse_user_defined_handle_call) == true

    handle_info_overridable_ast =
      if user_defined_handle_info? do
        []
      else
        [quote(do: defoverridable(handle_info: 2))]
      end

    handle_call_overridable_ast =
      if user_defined_handle_call? do
        []
      else
        [quote(do: defoverridable(handle_call: 3))]
      end

    quote do
      unquote_splicing(delegate_defs)

      def __eclipse_register_chains__ do
        unquote_splicing(register_calls)
        :ok
      end

      # Phase 6.1 — unconditional require so the appended Logger.warning/1
      # calls always resolve (review amendment 4 / OpenCode MEDIUM). MUST be
      # the FIRST statement after __eclipse_register_chains__/0 in the
      # __before_compile__/1 quote block — the three appended clauses below
      # unconditionally call Logger.warning/1, so the require is load-bearing
      # in EVERY plugin module regardless of whether the plugin already
      # requires Logger elsewhere. No grep-then-decide branch.
      require Logger

      # D-02 — re-establish `defoverridable` ONLY when the user did NOT
      # define the callback. When the user did define it, our defs APPEND
      # clauses (source-order match: user clause first, our defaults after).
      unquote_splicing(handle_info_overridable_ast)
      unquote_splicing(handle_call_overridable_ast)

      # ------------------------------------------------------------------
      # Moved from __using__/1 per CONTEXT.md D-02.
      # handle_info({:trigger_match, id, captures, segment, conn_pid}, state) — D-09
      # Phase 06 arity-4 dispatch (5-tuple notify envelope from
      # Eclipse.Middleware.TriggerDispatcher's notify/4).
      # ------------------------------------------------------------------
      @impl GenServer
      def handle_info(
            {:trigger_match, id, captures, %Eclipse.Segment{} = segment, conn_pid},
            state
          )
          when is_pid(conn_pid) or is_nil(conn_pid) do
        case apply(__MODULE__, id, [captures, segment, conn_pid, state]) do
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

      # Phase 6.1 Req. 10 — default no-op for :chain_cancelled; author-defined
      # clauses in the module body match first per D-02.
      def handle_info({:chain_cancelled, _id, _reason}, state), do: {:noreply, state}

      # Moved from __using__/1 per CONTEXT.md D-02.
      # Catch-all — preserves backward compatibility with stray messages.
      def handle_info(_msg, state), do: {:noreply, state}

      # ------------------------------------------------------------------
      # Moved from __using__/1 per CONTEXT.md D-02.
      # handle_call({:resolve_conditional, id, ctx, seg}, _from, state)
      # — arity-3 dispatch. `ctx` is a %Eclipse.MatchContext{} (unified shape
      # across length-1 triggers and length-N chains; resolvers pattern-match
      # on `frames` for positional captures or on `merged` for named
      # captures). Conditional resolvers run synchronously and do NOT receive
      # conn_pid (WARNING dim 7) — that is the only arity asymmetry with the
      # async arity-4 reactive handlers.
      # ------------------------------------------------------------------
      @impl GenServer
      def handle_call(
            {:resolve_conditional, id, ctx, %Eclipse.Segment{} = seg},
            _from,
            state
          ) do
        case apply(__MODULE__, id, [ctx, seg, state]) do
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
    end
  end

  # ---------------------------------------------------------------------------
  # build_pattern_registry!/2 — read @pattern accumulator + validate.
  # ---------------------------------------------------------------------------
  @doc false
  defp build_pattern_registry!(module, env) do
    patterns = Module.get_attribute(module, :pattern) || []

    Enum.reduce(patterns, %{}, fn kw, acc ->
      if is_list(kw) do
        Enum.reduce(kw, acc, &validate_and_register_pattern!(&1, &2, module, env))
      else
        raise CompileError,
          file: env.file,
          line: env.line,
          description:
            "@pattern must be a keyword list (e.g. @pattern foo: ~r/.../); got #{inspect(kw)}"
      end
    end)
  end

  defp validate_and_register_pattern!({name, regex}, acc, module, env) do
    unless is_atom(name) do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "@pattern keys must be atoms; got #{inspect(name)}. " <>
            "Use the keyword form: @pattern foo: ~r/.../"
    end

    source =
      cond do
        is_struct(regex, Regex) ->
          # Plain ~r/.../ value: validate no modifiers, then take source.
          case Regex.opts(regex) do
            [] ->
              :ok

            opts ->
              raise CompileError,
                file: env.file,
                line: env.line,
                description:
                  "@pattern #{inspect(name)} has regex modifiers " <>
                    "(#{inspect(opts)}) which are not supported in v1; use plain ~r/.../"
          end

          Regex.source(regex)

        is_binary(regex) ->
          # Raw string value: required when the @pattern source itself contains
          # (?&name) references, since the ~r/.../ sigil compiles eagerly and
          # PCRE would reject "reference to non-existent subpattern" before our
          # macro runs. Substitution happens later in substitute_one!/4.
          regex

        true ->
          raise CompileError,
            file: env.file,
            line: env.line,
            description:
              "@pattern #{inspect(name)} must be a Regex or a raw string; got #{inspect(regex)}"
      end

    if source =~ ~r/\(\?<\w+>/ do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "@pattern source cannot contain named capture groups (?<name>...). " <>
            "Use non-capturing groups (?:...) instead, or move the capture into a regex " <>
            "that uses the @pattern via (?&name)."
    end

    if Map.has_key?(acc, name) do
      raise CompileError,
        file: env.file,
        line: env.line,
        description: "@pattern #{inspect(name)} declared multiple times in #{inspect(module)}"
    end

    Map.put(acc, name, source)
  end

  # ---------------------------------------------------------------------------
  # build_chain_groups!/3 — partition decorators into per-def chain groups.
  # ---------------------------------------------------------------------------
  #
  # Walks `raw_groups` (lexical order: [{def_name, def_arity, def_line}, ...])
  # against `sorted_tagged` (line order). Each def's chain owns the entries
  # whose lines fall in the half-open range [prev_def_line, def_line).
  #
  # The @eclipse_alias second-pass loop was removed in the Phase 6 amendment —
  # alias use case is folded into `oc_match SPEC, :client, ...`.
  @doc false
  defp build_chain_groups!(env, raw_groups, sorted_tagged) do
    {chain_groups, _remaining_tagged, _prev_line} =
      Enum.reduce(
        raw_groups,
        {[], sorted_tagged, 0},
        fn {def_name, def_arity, def_line}, {groups_acc, remaining_tagged, prev_line} ->
          # Decorators (oc_match/oc_then/oc_then_maybe) for this def: those
          # with lines in [prev_line, def_line).
          {def_decorators, rest_tagged} =
            Enum.split_while(remaining_tagged, fn {_kind, _spec, _flags, line} ->
              line >= prev_line and line < def_line
            end)

          # Split the def's oc_match/oc_then/oc_then_maybe decorators into
          # chains: each `:match` starts a new chain; `:then` and `:then_maybe`
          # extend the previous chain. Validation: orphan `:then` / `:then_maybe`
          # without a preceding `:match` raises CompileError.
          chains_for_def =
            split_decorators_into_chains!(def_decorators, def_name, def_arity, env)

          {Enum.reverse(chains_for_def) ++ groups_acc, rest_tagged, def_line}
        end
      )

    Enum.reverse(chain_groups)
  end

  # Walks line-sorted decorators for one def and splits them into chains.
  # Each `:match` starts a new chain (from `oc_match`); `:then` and
  # `:then_maybe` (from `oc_then` / `oc_then_maybe`) extend the previous chain.
  # Orphan `:then` / `:then_maybe` raises CompileError.
  defp split_decorators_into_chains!(decorators, def_name, def_arity, env) do
    {chains, current_chain_steps} =
      Enum.reduce(decorators, {[], []}, fn {kind, spec, flags, _line}, {chains_acc, current} ->
        step = build_step!(kind, spec, flags, def_name, env)

        case {kind, current} do
          {:match, []} ->
            # First match — start the first chain.
            {chains_acc, [step]}

          {:match, _} ->
            # New match — close the current chain and start a fresh one.
            closed = make_chain_record(def_name, def_arity, Enum.reverse(current))
            {[closed | chains_acc], [step]}

          {k, []} when k in [:then, :then_maybe] ->
            raise CompileError,
              file: env.file,
              line: env.line,
              description:
                "`oc_#{k}` declared without a preceding `oc_match` for #{inspect(def_name)} " <>
                  "in #{inspect(env.module)}"

          {k, _} when k in [:then, :then_maybe] ->
            {chains_acc, [step | current]}
        end
      end)

    final_chains =
      case current_chain_steps do
        [] -> chains
        _ -> [make_chain_record(def_name, def_arity, Enum.reverse(current_chain_steps)) | chains]
      end

    Enum.reverse(final_chains)
  end

  defp make_chain_record(def_name, def_arity, steps) do
    %{
      def_name: def_name,
      def_arity: def_arity,
      steps: steps,
      step_count: length(steps)
    }
  end

  # build_step!/5 normalizes a (kind, spec, flags, def_name) tuple into a
  # chain-step map. Flags from the macro carry direction + effect_kind +
  # optional :replace_closure_ast (AST term for inline-closure :replace).
  @doc false
  defp build_step!(kind, spec, flags, _def_name, env)
       when kind in [:match, :then, :then_maybe] do
    case spec do
      {source, pattern} when is_atom(source) ->
        normalize_tuple_step!(kind, source, pattern, [], flags, env)

      {source, pattern, opts} when is_atom(source) and is_list(opts) ->
        normalize_tuple_step!(kind, source, pattern, opts, flags, env)

      other ->
        raise CompileError,
          file: env.file,
          line: env.line,
          description:
            "#{kind} expects {source, pattern} or {source, pattern, opts}; " <>
              "got #{inspect(other)}"
    end
  end

  defp normalize_tuple_step!(kind, source, pattern, opts, flags, env) do
    unless source in [:line, :prompt, :gmcp] do
      raise CompileError,
        file: env.file,
        line: env.line,
        description: "#{kind} source must be :line | :prompt | :gmcp — got #{inspect(source)}"
    end

    case {source, pattern} do
      {s, %Regex{}} when s in [:line, :prompt] ->
        :ok

      # Phase 6 — :line/:prompt patterns can ALSO be raw strings (compiled
      # post-substitution at __before_compile__ time). Required for patterns
      # with (?&name) references that won't compile via the ~r/.../ sigil
      # because PCRE rejects "reference to non-existent subpattern" before
      # our macro gets a chance to substitute.
      {s, b} when s in [:line, :prompt] and is_binary(b) ->
        :ok

      {:gmcp, b} when is_binary(b) ->
        :ok

      _ ->
        raise CompileError,
          file: env.file,
          line: env.line,
          description:
            "#{kind} pattern must be a Regex or string for :line/:prompt or a binary for :gmcp — " <>
              "got source #{inspect(source)} with pattern #{inspect(pattern)}"
    end

    # Phase 6.1 Plan 02 (Task 3) — spec-opt key whitelist gate. Pre-existing
    # bug fix folded into 6.1: prior to this site, ANY keyword key was
    # silently accepted, so typos like `timout:` would compile cleanly and
    # disappear. Reject unknown keys with a friendly CompileError that lists
    # the allowed set. Phase 6.2 will extend this whitelist mechanically
    # (no pre-reservation per project no-back-compat rule).
    validate_spec_opt_keys!(opts, env)

    # Direction comes from positional flag (NOT spec opts).
    direction = Keyword.get(flags, :direction, :server)

    unless direction in [:server, :client] do
      raise CompileError,
        file: env.file,
        line: env.line,
        description: "#{kind} :direction must be :server | :client — got #{inspect(direction)}"
    end

    # Effect comes from positional flag. The macro encodes inline :replace
    # closures as `effect_kind: :replace, replace_closure_ast: AST`.
    # validate_chain!/2 still enforces effect-on-terminator + length-1 rules.
    effect_declared = build_effect_declared(flags)

    modifiers =
      %{}
      |> maybe_put(:repeating, Keyword.get(opts, :repeating))
      |> maybe_put(:multimatch, Keyword.get(opts, :multimatch))
      |> maybe_put(:context, Keyword.get(opts, :context))

    %{
      kind: kind,
      source: source,
      pattern: pattern,
      direction: direction,
      modifiers: modifiers,
      context: Keyword.get(opts, :context),
      options: opts,
      effect_declared: effect_declared,
      id_override: Keyword.get(opts, :id, nil),
      # `as:` spec modifier overrides the auto-derived step
      # name. nil here means "auto-derive in the post-build pass". The actual
      # value (atom) is filled in by `assign_step_names!/1` before the chain
      # is registered.
      step_name: Keyword.get(opts, :as, nil),
      # Phase 6.1 Plan 02 (Task 3) — surface chain-root timer keys to the
      # top level of the step map for validate_chain!/2's consumption. The
      # `:repeating`/`:multimatch`/`:context` keys are step-level modifiers;
      # `:id`/`:as`/`:reset_on_prompt`/`:timeout`/`:idle_timeout` are
      # chain-root metadata when used on the FIRST step. validate_chain!/2
      # (Task 4b) sources `raw_timeout` / `raw_idle_timeout` from these
      # fields on `first_step` ONLY — non-first-step occurrences of these
      # keys are accepted by the whitelist (above) but never propagate to
      # the chain-root level (review amendment 5; pattern_macro_test.exs
      # Test 9 verifies this contract behaviorally). `:infinity` is
      # preserved verbatim here; normalization to `nil` happens in
      # validate_chain!/2.
      timeout: Keyword.get(opts, :timeout),
      idle_timeout: Keyword.get(opts, :idle_timeout),
      # Phase 6.2 Req 5 — chain-root-only enabled bit; validate_chain!/2
      # reads this from first_step only. Non-first-step enabled: values are
      # accepted by the whitelist but nil here (silently ignored).
      enabled: Keyword.get(opts, :enabled)
    }
  end

  # Phase 6.1 Plan 02 (Task 3) — reject keys not in @allowed_spec_opt_keys.
  # Phase 6.2 Req 10 — dedicated arm for :gag_once / :replace_once BEFORE the
  # unknown-key fallback so the message includes the runtime API pointer.
  defp validate_spec_opt_keys!(opts, env) do
    Enum.each(Keyword.keys(opts), fn
      key when key in [:gag_once, :replace_once] ->
        arity =
          case key do
            :gag_once -> "1,2"
            :replace_once -> "2,3"
          end

        raise CompileError,
          file: env.file,
          line: env.line,
          description:
            "spec-opt `:#{key}` is a runtime-only effect; use " <>
              "`Eclipse.Triggers.#{key}/#{arity}` at runtime instead. " <>
              "Declarative one-shot effects are not supported because " <>
              "'fire once then revert' only has meaning relative to a runtime state change."

      key ->
        unless key in @allowed_spec_opt_keys do
          raise CompileError,
            file: env.file,
            line: env.line,
            description:
              "#{@unknown_spec_opt_phrase} `:#{key}` on `oc_match` — " <>
                "allowed keys: #{inspect(@allowed_spec_opt_keys)}"
        end
    end)
  end

  # Translate the per-step flags (from the macro positional surface) into the
  # `effect_declared` representation used by validate_chain!/2 and stored
  # uniformly in chain.effect after List.last/1 selection.
  #
  # The :replace shape is `{:replace_via_ast, closure_ast}` — a tagged form
  # that build_register_calls/1 splices directly into the runtime register
  # call (Macro.escape on a real `fn` value is not safe; AST-as-data round-
  # trips through Module.put_attribute losslessly).
  defp build_effect_declared(flags) do
    case Keyword.get(flags, :effect_kind) do
      nil -> nil
      :gag -> :gag
      :conditional -> :conditional
      :replace -> {:replace_via_ast, Keyword.fetch!(flags, :replace_closure_ast)}
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # ---------------------------------------------------------------------------
  # substitute_patterns!/3 — fixed-point (?&name) inlining (Pitfall 3 depth cap).
  # ---------------------------------------------------------------------------
  @doc false
  defp substitute_patterns!(chain, registry, env) do
    new_steps =
      Enum.map(chain.steps, fn step ->
        case step.pattern do
          %Regex{} = re ->
            new_source = substitute_one!(Regex.source(re), registry, env, 0)
            %{step | pattern: Regex.compile!(new_source)}

          source when is_binary(source) and step.source in [:line, :prompt] ->
            # Phase 6 — :line/:prompt patterns provided as raw strings get
            # substituted then compiled here (the ~r/.../ sigil can't be used
            # for sources containing (?&name) references — see
            # normalize_tuple_step!/6 string-pattern clause).
            new_source = substitute_one!(source, registry, env, 0)
            %{step | pattern: Regex.compile!(new_source)}

          _ ->
            step
        end
      end)

    %{chain | steps: new_steps}
  end

  defp substitute_one!(_source, _registry, env, depth) when depth > 8 do
    raise CompileError,
      file: env.file,
      line: env.line,
      description: "cyclic @pattern reference detected after 8 substitution iterations"
  end

  defp substitute_one!(source, registry, env, depth) do
    case Regex.run(~r/\(\?&(\w+)\)/, source, capture: :all_but_first) do
      nil ->
        source

      [name_str] ->
        name = String.to_atom(name_str)

        case Map.fetch(registry, name) do
          {:ok, sub_source} ->
            new_source = String.replace(source, "(?&#{name_str})", sub_source)
            substitute_one!(new_source, registry, env, depth + 1)

          :error ->
            raise CompileError,
              file: env.file,
              line: env.line,
              description: "unknown @pattern :#{name_str} referenced via (?&#{name_str})"
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Phase 6.1 Plan 02 (Task 4a) — cancel_on grouping + per-chain attachment.
  # ---------------------------------------------------------------------------
  # cancel_on entries accumulate as `{spec_value, flags_kwlist, line}` triples
  # in `:eclipse_cancel_on`. group_cancel_on_by_def!/2 walks the def-line
  # markers (the same `{def_name, def_arity, def_line}` triples used by
  # build_chain_groups!/3) and returns a `%{def_name => [cancel_entry, ...]}`
  # map where each cancel_entry has the shape `%{source, pattern, modifiers}`.
  #
  # attach_cancel_on_to_chains/2 augments each chain_group map with a
  # `:cancel_on` field carrying the list for its `def_name`. (Multiple
  # oc_match chains under the same def share the same cancel_on list — the
  # multi-chain-per-def case is rare and the cancel-pattern semantics
  # naturally apply per-chain at runtime.)
  @doc false
  defp group_cancel_on_by_def!(raw_groups, raw_cancel_on) do
    sorted_cancels = Enum.sort_by(raw_cancel_on, fn {_spec, _flags, line} -> line end)

    {by_def, _remaining, _prev_line} =
      Enum.reduce(
        raw_groups,
        {%{}, sorted_cancels, 0},
        fn {def_name, _def_arity, def_line}, {acc, remaining, prev_line} ->
          {for_def, rest} =
            Enum.split_while(remaining, fn {_spec, _flags, line} ->
              line >= prev_line and line < def_line
            end)

          entries = Enum.map(for_def, fn {spec, _flags, _line} -> cancel_on_entry!(spec) end)
          {Map.put(acc, def_name, entries), rest, def_line}
        end
      )

    by_def
  end

  # cancel_on takes a 2-tuple `{source, pattern}` (the macro arity-1 form is
  # the only path that emits an accumulator entry; arity-2/arity-3 forms raise
  # CompileError at write time, so 3-tuple SPECs never reach this helper).
  defp cancel_on_entry!({source, pattern})
       when source in [:line, :prompt, :gmcp] and
              (is_struct(pattern, Regex) or is_binary(pattern)) do
    %{source: source, pattern: pattern, modifiers: %{}}
  end

  defp cancel_on_entry!(other) do
    raise CompileError,
      description:
        "cancel_on expects {source, pattern} where source is :line | :prompt | :gmcp; " <>
          "got #{inspect(other)}"
  end

  defp attach_cancel_on_to_chains(chain_groups, cancel_on_by_def) do
    Enum.map(chain_groups, fn chain ->
      entries = Map.get(cancel_on_by_def, chain.def_name, [])
      Map.put(chain, :cancel_on, entries)
    end)
  end

  # Phase 6.1 — fixed-point (?&name) substitution for cancel_on patterns,
  # mirroring substitute_patterns!/3's behavior on in-chain steps.
  defp substitute_cancel_on_patterns!(chain, registry, env) do
    new_cancel_on =
      Enum.map(chain.cancel_on || [], fn entry ->
        case entry.pattern do
          %Regex{} = re ->
            new_source = substitute_one!(Regex.source(re), registry, env, 0)
            %{entry | pattern: Regex.compile!(new_source)}

          source when is_binary(source) and entry.source in [:line, :prompt] ->
            new_source = substitute_one!(source, registry, env, 0)
            %{entry | pattern: Regex.compile!(new_source)}

          _ ->
            entry
        end
      end)

    %{chain | cancel_on: new_cancel_on}
  end

  # ---------------------------------------------------------------------------
  # assign_step_names!/1 — Task 2 amendment.
  #
  # Walks the chain's steps and fills in `:step_name` where the author didn't
  # provide an `as:` override. First step is always `:match`; subsequent
  # steps are `:<kind>_<n>` where n is the 1-based count of that kind in the
  # chain to date. The author's explicit `as:` value (already stored on
  # `step.step_name` by build_step!/5) takes precedence.
  # ---------------------------------------------------------------------------
  @doc false
  defp assign_step_names!(chain) do
    {assigned, _counts} =
      chain.steps
      |> Enum.with_index()
      |> Enum.map_reduce(%{}, fn {step, idx}, counts ->
        cond do
          step.step_name != nil ->
            {step, counts}

          idx == 0 ->
            {%{step | step_name: :match}, counts}

          true ->
            kind = step.kind
            n = Map.get(counts, kind, 0) + 1
            {%{step | step_name: :"#{kind}_#{n}"}, Map.put(counts, kind, n)}
        end
      end)

    %{chain | steps: assigned}
  end

  # ---------------------------------------------------------------------------
  # validate_chain!/2 — effect-on-terminator (Req. 4) + root-kind + direction
  # + duplicate step-name check.
  # Phase 6 amendment: chain root is `:match` only (`:alias` retired).
  # ---------------------------------------------------------------------------
  @doc false
  defp validate_chain!(chain, env) do
    [first_step | _] = chain.steps

    # Duplicate `as:` (or duplicate auto-derived) step names
    # within a chain. Auto-derivation can never produce duplicates (the
    # `:<kind>_<n>` counter is monotonic per kind), so a duplicate here is
    # always either two `as:` overrides colliding, or an `as:` override
    # colliding with an auto-derived name. Either way, reject.
    step_names = Enum.map(chain.steps, & &1.step_name)
    dupe_step_names = step_names -- Enum.uniq(step_names)

    if dupe_step_names != [] do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "duplicate step name(s) #{inspect(Enum.uniq(dupe_step_names))} in chain " <>
            "#{inspect(chain.def_name)} — each step must have a unique `as:` value " <>
            "(or auto-derived name). Override one of the colliding steps with `as: :other`."
    end

    unless first_step.kind == :match do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "chain root must be `oc_match`; got `oc_#{first_step.kind}` for " <>
            "#{inspect(chain.def_name)}"
    end

    # Phase 6.1 SPEC Req. 2 / SPEC-AC line 324 — cancel_on requires length-N.
    # A cancel_on declaration on a length-1 chain is unambiguous user error:
    # there is no cursor to cancel (length-1 completes inline on the root
    # match per D-03 fast path). The corrective action is in the message.
    chain_cancel_on = Map.get(chain, :cancel_on, [])

    if chain_cancel_on != [] and chain.step_count == 1 do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "#{@cancel_on_length_n_required_phrase}: chain #{inspect(chain.def_name)} " <>
            "has a cancel_on decorator but only one step. Add an `oc_then` step to " <>
            "materialize a cursor, or declare a separate length-1 chain on the cancel " <>
            "line if only side-effects are needed."
    end

    # Effect on terminator only — Req. 4
    effects_per_step = Enum.map(chain.steps, & &1.effect_declared)

    if length(effects_per_step) > 1 do
      non_terminator_effects = Enum.drop(effects_per_step, -1) |> Enum.reject(&is_nil/1)

      if non_terminator_effects != [] do
        raise CompileError,
          file: env.file,
          line: env.line,
          description:
            "chain effect must be declared on the terminator step only; " <>
              "got #{inspect(non_terminator_effects)} on non-terminator steps for " <>
              "#{inspect(chain.def_name)}"
      end
    end

    direction = first_step.direction

    reset_on_prompt =
      case Keyword.fetch(first_step.options, :reset_on_prompt) do
        {:ok, v} -> v
        # Default `true` for any source that can see prompts (`:line` and
        # `:prompt`); `:gmcp` chains never see prompts so the field is moot.
        # Phase 6.x prompt-as-flush — when set, a prompt-boundary cursor sweep
        # FIRES the chain handler with whatever frames have accumulated before
        # clearing the cursor. This makes the prompt the natural terminator
        # for ad-hoc listings; chains that need to span prompts must opt out
        # explicitly with `reset_on_prompt: false`.
        :error -> first_step.source in [:line, :prompt]
      end

    # Phase 6.1 Plan 02 (Task 4b) — chain-root timer metadata. Sourced ONLY
    # from `first_step` (review amendment 5 / OpenCode Concern 5). Any
    # `timeout:` / `idle_timeout:` declared on a non-first step is accepted
    # by `validate_spec_opt_keys!/2`'s whitelist but never read here —
    # pattern_macro_test.exs's "non-first-step timer key silently ignored at
    # chain-root level" test verifies this contract behaviorally.
    raw_timeout = first_step.timeout
    raw_idle_timeout = first_step.idle_timeout

    # Phase 6.2 Req 5 — chain-root-only `enabled` bit. Sourced from
    # `first_step.enabled` only; non-first-step `enabled:` keywords are
    # silently ignored (mirrors reset_on_prompt / timeout / idle_timeout
    # chain-root-only semantic). Default true when absent (nil).
    enabled =
      case first_step.enabled do
        nil ->
          true

        v when is_boolean(v) ->
          v

        other ->
          raise CompileError,
            file: env.file,
            line: env.line,
            description:
              "`enabled:` must be a boolean — got #{inspect(other)} in chain " <>
                "#{inspect(chain.def_name)}"
      end

    # Site B (SPEC Req. 6/7 acceptance lines 336) — type validation.
    Enum.each([{:timeout, raw_timeout}, {:idle_timeout, raw_idle_timeout}], fn
      {_key, nil} ->
        :ok

      {_key, :infinity} ->
        :ok

      {_key, value} when is_integer(value) and value > 0 ->
        :ok

      {key, value} ->
        raise CompileError,
          file: env.file,
          line: env.line,
          description:
            "`#{key}:` value #{inspect(value)} #{@timer_value_invalid_phrase}; " <>
              "got #{inspect(value)} in chain #{inspect(chain.def_name)}"
    end)

    # Site C (SPEC Req. 6/7 acceptance lines 337-339) — length-N rejection.
    # Reject BEFORE :infinity normalization because length-1 + `timeout:
    # :infinity` is still nonsensical (no cursor to time out).
    cond do
      raw_timeout != nil and chain.step_count == 1 ->
        raise CompileError,
          file: env.file,
          line: env.line,
          description: "#{@timeout_length_n_required_phrase} (#{inspect(chain.def_name)})"

      raw_idle_timeout != nil and chain.step_count == 1 ->
        raise CompileError,
          file: env.file,
          line: env.line,
          description: "#{@idle_timeout_length_n_required_phrase} (#{inspect(chain.def_name)})"

      true ->
        :ok
    end

    # Site D (D-01 normalization) — resolve final timeout / idle_timeout
    # values. `:infinity` → `nil` (disabled). For `idle_timeout`, an
    # ABSENT value (nil) on a chain with `reset_on_prompt: false` resolves
    # to the implicit 10_000ms default (D-01); on a chain with
    # `reset_on_prompt: true` (or :gmcp default-false has been overridden),
    # nil stays nil.
    resolved_timeout =
      case raw_timeout do
        nil -> nil
        :infinity -> nil
        n when is_integer(n) and n > 0 -> n
      end

    resolved_idle_timeout =
      case raw_idle_timeout do
        nil ->
          if reset_on_prompt == false, do: 10_000, else: nil

        :infinity ->
          nil

        n when is_integer(n) and n > 0 ->
          n
      end

    # Site E (D-01 new class) — opting out of prompt-flush requires at
    # least one armed timer. If reset_on_prompt: false AND both resolved
    # timers are nil (omitted or :infinity), the cursor would have no way
    # to flush; the chain would leak frames indefinitely. Reject at
    # compile time.
    if chain.step_count > 1 and reset_on_prompt == false and
         resolved_timeout == nil and resolved_idle_timeout == nil do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "#{@both_timers_disabled_phrase} — chain #{inspect(chain.def_name)} has " <>
            "`reset_on_prompt: false` and both `timeout:` and `idle_timeout:` " <>
            "resolved to disabled (omitted or :infinity). Set one to a positive " <>
            "integer ms value, or remove `reset_on_prompt: false`."
    end

    effect = List.last(effects_per_step) || :none

    # `:gag`, `{:replace, _}`, `:gag_once`, and `{:replace_once, _}` are
    # length-1 only. On multi-step chains the terminator step is just the last
    # frame of an aggregate match — gagging or replacing only that line leaves
    # the prior frames visible, which is never what the author wants. Multi-step
    # chains may only declare `:none` (handler does the work) or `:conditional`
    # (handler decides).
    #
    # Phase 6.2 Req 11 — defense-in-depth extension for :gag_once and
    # {:replace_once, _}. Because Req 10 rejects these at the positional flag
    # surface earlier in the pipeline, this cond is reached only via a macro-
    # internal effect-field path (e.g. a future code path that sets effect:
    # :gag_once without going through parse_match_flag_arity2/2). The extension
    # ensures the length-1 constraint is complete for the full effect whitelist.
    if chain.step_count > 1 and
         (effect == :gag or match?({:replace_via_ast, _}, effect) or
            match?({:replace, _}, effect) or
            effect == :gag_once or match?({:replace_once, _}, effect)) do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "chain effect #{inspect(effect_for_error(effect))} is " <>
            "#{@length_1_only_error_phrase}; multi-step chains may only declare " <>
            ":none or :conditional. (#{inspect(chain.def_name)})"
    end

    # Site F — attach resolved timer values and enabled bit back to the chain
    # map. The build_register_calls/1 quote block reads chain.timeout /
    # chain.idle_timeout / chain.enabled via unquote/1 directly (positive
    # integer literals, nil, or boolean — all safe to unquote without
    # Macro.escape).
    Map.merge(chain, %{
      direction: direction,
      reset_on_prompt: reset_on_prompt,
      effect: effect,
      handler_fn: chain.def_name,
      timeout: resolved_timeout,
      idle_timeout: resolved_idle_timeout,
      # Phase 6.2 Req 5 — enabled bit from chain-root step (default true).
      enabled: enabled
    })
  end

  # Sanitize the internal `{:replace_via_ast, ast}` tag for user-facing error
  # messages so the AST blob doesn't end up in the CompileError text.
  defp effect_for_error({:replace_via_ast, _}), do: :replace
  defp effect_for_error(other), do: other

  # ---------------------------------------------------------------------------
  # assign_chain_ids!/2 — single chain → def_name; multiple → :"<def>_<n>".
  # ---------------------------------------------------------------------------
  @doc false
  defp assign_chain_ids!(chain_groups, _env) do
    # Group by def_name to detect multi-chain-per-def.
    by_def = Enum.group_by(chain_groups, & &1.def_name)

    chain_groups
    |> Enum.map_reduce(%{}, fn chain, counter ->
      siblings = Map.get(by_def, chain.def_name, [])

      id =
        cond do
          # Honor explicit :id override on the root step (if any).
          chain.steps |> hd() |> Map.get(:id_override) != nil ->
            chain.steps |> hd() |> Map.get(:id_override)

          length(siblings) == 1 ->
            chain.def_name

          true ->
            n = Map.get(counter, chain.def_name, 0) + 1
            :"#{chain.def_name}_#{n}"
        end

      new_counter = Map.update(counter, chain.def_name, 1, &(&1 + 1))
      {Map.put(chain, :id, id), new_counter}
    end)
    |> elem(0)
  end

  # ---------------------------------------------------------------------------
  # validate_handler_arities!/2 — arity 4 for non-conditional, arity 3 for
  # conditional resolvers.
  # ---------------------------------------------------------------------------
  @doc false
  defp validate_handler_arities!(env, chain_groups) do
    defs = Module.definitions_in(env.module, :def)

    Enum.each(chain_groups, fn chain ->
      expected_arity =
        case chain.effect do
          :conditional -> 3
          _ -> 4
        end

      unless {chain.handler_fn, expected_arity} in defs do
        raise CompileError,
          file: env.file,
          line: env.line,
          description:
            "chain expects an arity-#{expected_arity} handler function " <>
              "`#{chain.handler_fn}/#{expected_arity}` " <>
              "(#{handler_signature_description(expected_arity)}); " <>
              "not found in #{inspect(env.module)}"
      end
    end)
  end

  defp handler_signature_description(4), do: "captures, segment, conn_pid, state"
  defp handler_signature_description(3), do: "captures, segment, state"

  # ---------------------------------------------------------------------------
  # validate_uniqueness!/2 — duplicate id within a module = compile error.
  # ---------------------------------------------------------------------------
  @doc false
  defp validate_uniqueness!(env, chain_groups) do
    ids = Enum.map(chain_groups, & &1.id) |> Enum.reject(&is_nil/1)
    dupes = ids -- Enum.uniq(ids)

    if dupes != [] do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "duplicate chain id(s) in #{inspect(env.module)}: " <>
            "#{inspect(Enum.uniq(dupes))}"
    end
  end

  # ---------------------------------------------------------------------------
  # build_delegate_defs/1 — for chains where id != handler_fn, generate a
  # delegate def `id(captures, seg, conn_pid, state) -> handler_fn(...)`.
  # ---------------------------------------------------------------------------
  @doc false
  defp build_delegate_defs(chain_groups) do
    chain_groups
    |> Enum.filter(fn c -> c.id != c.handler_fn end)
    |> Enum.map(fn c ->
      id = c.id
      fn_name = c.handler_fn
      arity = if c.effect == :conditional, do: 3, else: 4

      case arity do
        3 ->
          quote do
            @doc false
            def unquote(id)(captures, segment, state) do
              unquote(fn_name)(captures, segment, state)
            end
          end

        4 ->
          quote do
            @doc false
            def unquote(id)(captures, segment, conn_pid, state) do
              unquote(fn_name)(captures, segment, conn_pid, state)
            end
          end
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # build_register_calls/1 — emit one Eclipse.Triggers.register_chain/1 call
  # per chain. Length-1 and length-N both register as %Eclipse.Chain{} per
  # Plan 04B's unified registration shape.
  #
  # `chain.effect` may carry `{:replace_via_ast, closure_ast}` for
  # inline `:replace` closures (literal-value or do-block forms). The closure
  # AST is spliced into the runtime register call directly — Macro.escape on
  # a real `fn` value is unsafe (closures don't round-trip), but the AST is
  # plain data and can be unquoted into the generated function body.
  # ---------------------------------------------------------------------------
  @doc false
  defp build_register_calls(chain_groups) do
    Enum.map(chain_groups, fn chain ->
      # Strip macro-internal step fields before registration so the dispatcher
      # only sees the runtime fields it expects.
      runtime_steps =
        Enum.map(chain.steps, fn step ->
          %{
            kind: step.kind,
            source: step.source,
            pattern: step.pattern,
            modifiers: step.modifiers,
            # Runtime step_name plumbed into the dispatcher
            # via the chain skeleton. The dispatcher reads `step.step_name`
            # in build_frame/5 and threads it onto the constructed Frame.
            step_name: step.step_name
          }
          |> Map.put(:context, Map.get(step, :context))
        end)

      effect_quoted =
        case chain.effect do
          {:replace_via_ast, closure_ast} ->
            # Splice the closure AST directly — it evaluates to a real `fn`
            # at the user's compile time inside __eclipse_register_chains__/0.
            quote do: {:replace, unquote(closure_ast)}

          other ->
            # :none / :gag / :conditional / legacy {:replace, &Mod.f/2} —
            # safely escapable.
            quote do: unquote(Macro.escape(other))
        end

      # Phase 6.1 Plan 02 (Task 4a) — cancel_on field carries a list of maps
      # whose `:pattern` is `Regex.t()` (post-substitution). Macro.escape is
      # required because list-of-maps containing Regex.t() values is NOT
      # literal AST.
      cancel_on_quoted = Macro.escape(Map.get(chain, :cancel_on, []))

      quote do
        if Process.whereis(Eclipse.Middleware.TriggerDispatcher) do
          Eclipse.Triggers.register_chain(%Eclipse.Chain{
            id: unquote(chain.id),
            owner: self(),
            direction: unquote(chain.direction),
            steps: unquote(Macro.escape(runtime_steps)),
            step_count: unquote(chain.step_count),
            effect: unquote(effect_quoted),
            reset_on_prompt: unquote(chain.reset_on_prompt),
            handler_fn: unquote(chain.handler_fn),
            # Phase 6.1 Plan 02 (Task 4a) — cancel_on field on the chain skeleton.
            cancel_on: unquote(cancel_on_quoted),
            # Phase 6.1 Plan 02 (Task 4b) — resolved timer fields. Both are
            # `nil | pos_integer()` after validate_chain!/2's normalization,
            # so they are safe to unquote/1 directly without Macro.escape.
            timeout: unquote(chain.timeout),
            idle_timeout: unquote(chain.idle_timeout),
            # Phase 6.2 Req 5 — boolean `enabled` bit is unquote-safe
            # without Macro.escape (no struct/reference in a boolean).
            enabled: unquote(chain.enabled),
            notify: self()
          })
        end
      end
    end)
  end
end
