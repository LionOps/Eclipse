defmodule Eclipse.Middleware.TriggerDispatcher.Validation do
  @moduledoc false
  # Pure registration-time validation predicates for
  # Eclipse.Middleware.TriggerDispatcher. Covers trigger registration
  # (register/update) and chain registration (register_chain).

  # ---------------------------------------------------------------------------
  # Trigger validation (used by handle_call({:register, ...}) and
  # handle_call({:update, ...}) in the dispatcher)
  # ---------------------------------------------------------------------------

  def validate_source_pattern(%Eclipse.Trigger{source: s, pattern: %Regex{}})
      when s in [:line, :prompt],
      do: :ok

  def validate_source_pattern(%Eclipse.Trigger{source: :gmcp, pattern: p})
      when is_binary(p) and byte_size(p) > 0,
      do: :ok

  def validate_source_pattern(_), do: {:error, :invalid_pattern}

  def validate_effect(%Eclipse.Trigger{effect: :none}), do: :ok
  def validate_effect(%Eclipse.Trigger{effect: :gag}), do: :ok

  # A :conditional trigger needs `notify` set to a pid so the dispatcher can
  # `GenServer.call` it for resolution. Registering without a notify pid would
  # leave the hot-path apply_effect/3 logging a Logger.warning per matching
  # segment forever; fail fast at registration instead. The macro-injected
  # `oc_match` path always supplies `notify: self()`, so this only affects
  # imperative Eclipse.Triggers.register/1 callers (tests + future plugins).
  def validate_effect(%Eclipse.Trigger{effect: :conditional, notify: pid}) when is_pid(pid),
    do: :ok

  def validate_effect(%Eclipse.Trigger{effect: :conditional}),
    do: {:error, :conditional_requires_notify}

  def validate_effect(%Eclipse.Trigger{effect: {:replace, fun}}) when is_function(fun, 2),
    do: :ok

  def validate_effect(_), do: {:error, :invalid_effect}

  # ---------------------------------------------------------------------------
  # Chain validation (used by handle_call({:register_chain, ...}))
  # ---------------------------------------------------------------------------

  # Chain registration helpers.
  def validate_chain_shape(%Eclipse.Chain{steps: [_ | _] = steps, step_count: count})
      when is_integer(count) and count > 0 do
    if length(steps) == count, do: :ok, else: {:error, :invalid_pattern}
  end

  def validate_chain_shape(_), do: {:error, :invalid_pattern}

  def validate_chain_effect(%Eclipse.Chain{effect: :none}), do: :ok
  def validate_chain_effect(%Eclipse.Chain{effect: :conditional}), do: :ok

  # `:gag` and `{:replace, _}` are length-1 only — mirrors the macro's
  # compile-time rule at `lib/eclipse/plugin.ex` (validate_chain!/2). Without
  # the runtime check, direct `Eclipse.Triggers.register_chain/1` callers
  # (tests, future PubSub hooks, any non-macro registration path) would
  # bypass the rule. On a multi-step chain only the terminator frame would
  # be gagged/replaced, leaving prior frames visible — never what the
  # author wants.
  def validate_chain_effect(%Eclipse.Chain{effect: :gag, step_count: 1}), do: :ok

  def validate_chain_effect(%Eclipse.Chain{effect: :gag}),
    do: {:error, :effect_requires_length_1}

  def validate_chain_effect(%Eclipse.Chain{effect: {:replace, fun}, step_count: 1})
      when is_function(fun, 2),
      do: :ok

  def validate_chain_effect(%Eclipse.Chain{effect: {:replace, fun}}) when is_function(fun, 2),
    do: {:error, :effect_requires_length_1}

  # Req 11 — :gag_once and {:replace_once, _} are length-1 only. Mirrors the
  # :gag / {:replace, _} clause pairs above. The runtime :arm_one_shot handler
  # enforces the same rule for direct mutations; this validation gate blocks
  # imperative register_chain/1 callers from bypassing the rule.
  def validate_chain_effect(%Eclipse.Chain{effect: :gag_once, step_count: 1}), do: :ok

  def validate_chain_effect(%Eclipse.Chain{effect: :gag_once}),
    do: {:error, :effect_requires_length_1}

  def validate_chain_effect(%Eclipse.Chain{effect: {:replace_once, _}, step_count: 1}), do: :ok

  def validate_chain_effect(%Eclipse.Chain{effect: {:replace_once, _}}),
    do: {:error, :effect_requires_length_1}

  def validate_chain_effect(_), do: {:error, :invalid_effect}

  # Chain skeletons live in the chain-skeletons ETS table, not GenServer state,
  # so duplicate detection is a single ETS lookup. The table name is passed as
  # an arg so the canonical `@chain_skeletons_table` attribute lives in exactly
  # one module (Eclipse.Middleware.TriggerDispatcher).
  def check_chain_duplicate(%Eclipse.Chain{owner: owner, id: id}, chain_skeletons_table) do
    case :ets.lookup(chain_skeletons_table, {owner, id}) do
      [_] -> {:error, :duplicate}
      [] -> :ok
    end
  end

  # Validate every step's pattern, not just the first. ALL steps reach
  # match_chain_step/3 at runtime via the cursor walk, so a malformed mid-chain
  # step (e.g. pattern: "string" with source: :line) would silently hold the
  # chain open forever if it were not caught here at registration.
  def validate_all_chain_steps(steps) when is_list(steps) do
    Enum.reduce_while(steps, :ok, fn step, :ok ->
      case validate_chain_step(step) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  # Require `:modifiers` to be present in the step map. chain_runner.ex's cursor
  # walk accesses `step.modifiers` via dot syntax at 4 hot-path sites; a step
  # registered imperatively without the key would crash the conn process with
  # KeyError at runtime. The macro path always sets at least `modifiers: %{}`,
  # so this guard closes the imperative-API gap.
  def validate_chain_step(%{source: s, pattern: %Regex{}, modifiers: m} = _step)
      when s in [:line, :prompt],
      do: validate_modifiers(m)

  def validate_chain_step(%{source: :gmcp, pattern: p, modifiers: m} = _step)
      when is_binary(p) and byte_size(p) > 0,
      do: validate_modifiers(m)

  # Missing :modifiers key — the caller is the imperative API. Report it as
  # :invalid_modifiers (same atom used for malformed modifier shapes);
  # macro-path callers can't reach this clause.
  def validate_chain_step(%{source: s, pattern: %Regex{}}) when s in [:line, :prompt],
    do: {:error, :invalid_modifiers}

  def validate_chain_step(%{source: :gmcp, pattern: p}) when is_binary(p) and byte_size(p) > 0,
    do: {:error, :invalid_modifiers}

  def validate_chain_step(_), do: {:error, :invalid_pattern}

  # Validate the shape of step.modifiers. The macro authoring layer always
  # produces well-formed maps (boolean :repeating, list-of-atoms :multimatch),
  # but imperative `register_chain/1` callers (tests + future plugins) can
  # supply garbage that would silently misbehave at runtime. Returns :ok for an
  # empty/missing modifiers map.
  def validate_modifiers(m) when is_map(m) do
    cond do
      Map.has_key?(m, :repeating) and not is_boolean(m.repeating) ->
        {:error, :invalid_modifiers}

      Map.has_key?(m, :multimatch) and
          not (is_list(m.multimatch) and Enum.all?(m.multimatch, &is_atom/1)) ->
        {:error, :invalid_modifiers}

      true ->
        :ok
    end
  end

  def validate_modifiers(_), do: {:error, :invalid_modifiers}
end
