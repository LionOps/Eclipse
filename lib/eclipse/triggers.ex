defmodule Eclipse.Triggers do
  @moduledoc """
  Public API for trigger registration. Backed by ETS tables owned by
  `Eclipse.Middleware.TriggerDispatcher`; auto-cleanup via `Process.monitor`.

  Per CONTEXT.md D-23: triggers are keyed by `{owner_pid, id}` within their
  direction-tagged source-bucket. Cross-plugin id collisions are impossible by
  construction.

  ## ⚠ Cross-kind `{owner, id}` Uniqueness (imperative API only)

  `register/1` enforces uniqueness only within its trigger-bucket;
  `register_chain/1` enforces uniqueness only within the chain-skeleton
  table. The two namespaces are NOT mutually exclusive — a plugin can
  imperatively register a `%Eclipse.Trigger{owner: pid, id: :foo}` AND
  a `%Eclipse.Chain{owner: pid, id: :foo}` and both succeed.

  `unregister/2` then enumerates buckets via `Enum.find_value` and returns
  whichever record is found first; the other is orphaned in its bucket
  (the explicit chain-skeleton cleanup still runs but the chain marker
  remains in its source bucket with no skeleton to look up).

  **The macro DSL path is unaffected** — auto-id derivation
  (`__eclipse_register_chains__`/`__eclipse_register_triggers__`) prevents
  cross-kind collisions within a module. This constraint applies only to
  callers building structs and invoking `register/1` + `register_chain/1`
  directly with explicit overlapping ids — typically tests or future
  runtime-driven registration paths. Imperative callers MUST ensure
  `{owner, id}` is unique across both `register/1` and `register_chain/1`.

  Per CONTEXT.md D-26: tagged-tuple errors —
  `register/1` → `{:ok, id} | {:error, :duplicate | :invalid_pattern | :invalid_effect | :conditional_requires_notify}`;
  `register_chain/1` → `{:ok, id} | {:error, :duplicate | :invalid_pattern | :invalid_effect | :invalid_modifiers | :effect_requires_length_1}`;
  `unregister/1`, `unregister/2` → `:ok | {:error, :not_found}`;
  `update/2` → `:ok | {:error, :not_found | :invalid_pattern | :invalid_effect | :duplicate}`.

  ## ETS layout — six direction-tagged buckets (Phase 6 Plan 04A — D-04)

  Triggers are stored in **six named tables** —
  `:eclipse_triggers_server_line`, `:eclipse_triggers_server_prompt`,
  `:eclipse_triggers_server_gmcp`, `:eclipse_triggers_client_line`,
  `:eclipse_triggers_client_prompt`, `:eclipse_triggers_client_gmcp` — so
  `all_for_source/2` returns a single bucket without per-event filtering.
  This eliminates the per-segment direction + source filter that a flat
  layout would walk even when no triggers exist for the segment's
  direction/source pair.

  The 5.2 three-table layout (`:eclipse_triggers_line` / `_prompt` / `_gmcp`)
  was REPLACED outright per the Project Assumption (no backwards compatibility
  required through milestone 1). The 5.2 `all_for_source/1` entry point is
  removed in favor of `all_for_source/2`. Existing callers default to
  `direction: :server` automatically via the `Eclipse.Trigger.direction`
  field default (Plan 02).

  ## Hot-Path Warning for `{:replace, fn}` Closures (REVIEW REVISION)

  A trigger registered with `effect: {:replace, fun}` runs `fun.(captures, seg)`
  on the **connection's hot path** inside `Eclipse.ConnectionHandler` — the
  closure executes synchronously inside the chain runner, in the
  ConnectionHandler process, on every matching segment. The closure
  MUST NOT block: no `File.read`, no network IO, no `GenServer.call` of any
  kind. Use pure transformations only.

  For computation that needs the plugin's state or external IO, use
  `effect: :conditional` instead. Conditional resolvers run inside the plugin's
  own GenServer with a 50ms timeout (D-21). This isolates the connection
  process from slow plugin work.

  ## Imperative Trigger Volatility (REVIEW REVISION)

  Triggers registered **imperatively** at runtime — via
  `Eclipse.Triggers.register/1` from non-init code — are **lost** when
  `Eclipse.Middleware.TriggerDispatcher` restarts. The dispatcher recreates
  its ETS tables fresh on every start (Pitfall 3 recommendation b —
  delete-and-let-plugins-re-emit).

  **Declarative** `@trigger` declarations in plugin modules re-register
  automatically because the plugin's `init/1` invokes the macro-injected
  `__eclipse_register_triggers__/0` on every start, including restarts.

  Plugins that register triggers imperatively MUST re-register them in their
  own `eclipse_init/1` for restart durability — otherwise an imperative
  trigger is gone the moment the dispatcher restarts.

  ## ⚠ Regex Capture Name Source Constraint (atom-table safety)

  `Eclipse.Triggers.register_chain/1` accepts arbitrary `%Regex{}` patterns
  in step maps. The cursor walk calls `String.to_atom/1` on each named-
  capture group's name to build the `frame.captures` map. `String.to_atom/1`
  on attacker-controlled input grows the BEAM atom table unboundedly
  (atom table cap ~1M atoms; exceeding it crashes the VM).

  **Plugin authors MUST NOT build regex patterns from MUD-supplied strings**
  with attacker-controlled named-capture group names. Compile-time literal
  regexes and runtime patterns built from a bounded, plugin-source-controlled
  set of names are safe; anything sourced from server text, GMCP payload
  bodies, client input, or filesystem-loaded plugin config (where the file
  contents aren't part of the plugin's git history) is NOT.

  No runtime enforcement of this constraint exists today — the bounded-set
  invariant is the plugin author's responsibility. If/when a use case for
  runtime-generated capture names lands, switch to `String.to_existing_atom/1`
  with an explicit `Module.put_attribute(:__eclipse_capture_names__, ...)`
  pre-declaration step.

  ## Phase 6.2 — Lifecycle and one-shot effects

  ### enable/disable lifecycle

  Triggers have an `enabled` boolean field (default `true`). Disabling a
  trigger prevents it from matching on incoming segments; re-enabling resumes
  matching. No re-registration is required.

  The typical **combat-plugin "arm during prep, enable on combat entry"**
  pattern (`D-10`):

      # In eclipse_init/1 — register born-disabled (or register then disable)
      Eclipse.Triggers.register(%Eclipse.Trigger{id: :combat_trigger, enabled: false, ...})

      # On combat entry event:
      Eclipse.Triggers.enable(:combat_trigger)

      # On combat exit:
      Eclipse.Triggers.disable(:combat_trigger)

  This pattern keeps trigger registration in `eclipse_init/1` (for restart
  durability) while holding the trigger inactive between combat sessions.
  Do NOT call `disable_all` or `enable_all` at combat-tick frequency — call
  them at coarse-grained transitions (combat entry/exit) only (T-06.2-04-D1).

  ### Orthogonality of enabled state and one-shot effects (D-08)

  `enabled` and `effect` are **independent axes**:

  - Disabling a trigger does NOT consume a pending one-shot token.
  - Arming a one-shot (`gag_once/1,2`, `replace_once/2,3`) on a disabled
    trigger is allowed — the next match AFTER re-enable consumes the token.
  - There is no `{:error, :disabled}` return from any API in this module.

  ### One-shot effects via `gag_once` and `replace_once`

  `gag_once/1,2` and `replace_once/2,3` arm a single-fire effect on a
  registered trigger. The effect fires on the next matching segment, then
  the trigger automatically reverts to its original effect. Typical use:
  suppress the response to a background query command.

  **Last-call-wins semantics** (Req 8): calling `gag_once/1` twice before any
  match replaces the pending one-shot kind but preserves `original_effect`
  from the FIRST arm — so the eventual revert returns to the true original
  effect, not to an intermediate one-shot kind.

  **Notify-vs-revert ordering note** (WR-06): the ETS row is reverted BEFORE
  the `{:trigger_match, id, captures, seg, conn_pid}` notify is sent — so a
  handler that immediately re-reads `:ets.lookup(table, {owner, id})` upon
  receiving the notify will see the reverted row (effect: original, not the
  one-shot kind). This is per D-04 atomicity intent (single audit point for
  the revert) but is surprising for handlers that introspect ETS state.

  **Targets** (D-15 + D-18): `gag_once/1,2` and `replace_once/2,3` target
  both `%Eclipse.Trigger{}` rows registered via `register/1` AND **length-1
  chain markers** registered via `register_chain/1` or the `oc_match` DSL.
  Length-N chain markers (step_count > 1) return `{:error, :requires_length_1}`.

  The declarative `oc_match` DSL rejects `:gag_once` and `:replace_once` flags
  at both positional and spec-opt surfaces (Req 10 — Plan 05). Use the runtime
  API (`gag_once/1,2`, `replace_once/2,3`) for one-shot effects.

  ### Volatility

  All lifecycle state (`enabled`, `original_effect`) is ETS-backed and is
  lost when `Eclipse.Middleware.TriggerDispatcher` restarts (same volatility
  story as imperative `register/1` — see the "Imperative Trigger Volatility"
  section above). Plugins that need persistent lifecycle state must re-apply
  `disable/1` or `gag_once/1` from `eclipse_init/1`.
  """

  @server_line_table :eclipse_triggers_server_line
  @server_prompt_table :eclipse_triggers_server_prompt
  @server_gmcp_table :eclipse_triggers_server_gmcp
  @client_line_table :eclipse_triggers_client_line
  @client_prompt_table :eclipse_triggers_client_prompt
  @client_gmcp_table :eclipse_triggers_client_gmcp

  @all_tables [
    @server_line_table,
    @server_prompt_table,
    @server_gmcp_table,
    @client_line_table,
    @client_prompt_table,
    @client_gmcp_table
  ]

  @doc """
  Register a trigger. The owner is taken from the trigger struct (typically
  `self()` — the plugin's own pid for declarative `@trigger` bodies, since
  D-14 fixes `notify == owner == self()` for declarative registration).

  Per Plan 04A: triggers register into ONE OF SIX direction-tagged
  source-bucketed ETS tables, selected by `(t.direction, t.source)`. The
  legacy 5.2 callers default to `direction: :server` via the `Trigger`
  struct's field default (Plan 02). Same-source-and-direction duplicate
  `{owner, id}` returns `{:error, :duplicate}`; cross-bucket id collisions
  are NOT detected (different bucket = different table — by design per D-23).

  Returns `{:ok, id}` or `{:error, :duplicate | :invalid_pattern | :invalid_effect}`
  per D-26.

  ⚠ HOT-PATH WARNING (REVIEW REVISION): if `effect` is `{:replace, fun}`,
  `fun` runs on the connection's **hot path** inside `Eclipse.ConnectionHandler`.
  Pure functions only — no blocking IO, no `GenServer.call` of any kind.
  Use `:conditional` if you need plugin-state access or external IO; the
  conditional resolver runs inside the plugin's own GenServer with a 50ms
  timeout (D-21).
  """
  @spec register(Eclipse.Trigger.t()) ::
          {:ok, atom()}
          | {:error,
             :duplicate
             | :invalid_pattern
             | :invalid_effect
             | :conditional_requires_notify}
  def register(%Eclipse.Trigger{} = trigger) do
    GenServer.call(Eclipse.Middleware.TriggerDispatcher, {:register, trigger})
  end

  @doc """
  Register a chain skeleton (multi-step trigger). Materialized at compile time
  by the @match/@then/@then_maybe macros (Plan 05); also callable imperatively
  for testing.

  The skeleton is stored in the `:eclipse_chain_skeletons` ETS table
  (HI-02) keyed by `{chain.owner, chain.id}`. The first step's pattern is
  registered into the appropriate direction-tagged bucket as a chain-marker
  map for ALL chains (length-1 and length-N) per Plan 04B's unified shape.
  Length-1 chains complete inline in the bucket walk; length-N chains
  write a cursor row and advance it in the cursor walk until the terminator
  step fires.

  Returns `{:ok, id}` or
  `{:error, :duplicate | :invalid_pattern | :invalid_effect | :invalid_modifiers | :effect_requires_length_1}`.

  `:invalid_modifiers` (IN-06) flags a step whose `:modifiers` map has a
  non-boolean `:repeating` or a non-`list-of-atoms` `:multimatch`.

  `:effect_requires_length_1` flags a multi-step chain (`step_count > 1`)
  declaring `:gag` or `{:replace, _}` — both effects are length-1 only.
  Mirrors the macro's compile-time rule (`Eclipse.Plugin.validate_chain!/2`)
  so direct `register_chain/1` callers can't bypass it. Multi-step chains
  may only declare `:none` or `:conditional`.
  """
  @spec register_chain(Eclipse.Chain.t()) ::
          {:ok, atom()}
          | {:error,
             :duplicate
             | :invalid_pattern
             | :invalid_effect
             | :invalid_modifiers
             | :effect_requires_length_1}
  def register_chain(%Eclipse.Chain{} = chain) do
    GenServer.call(Eclipse.Middleware.TriggerDispatcher, {:register_chain, chain})
  end

  # ---------------------------------------------------------------------------
  # Phase 6.2 — Lifecycle API: enable/1,2, disable/1,2, enable_all/0,1,
  # disable_all/0,1 + One-shot arming: gag_once/1,2, replace_once/2,3
  # ---------------------------------------------------------------------------

  @doc """
  Enable a trigger owned by the calling process. Returns `:ok` or
  `{:error, :not_found}`.

  Owner is inferred from `self()`. See `enable/2` for the explicit-owner form
  (mirrors `unregister/1,2` symmetry per D-07).

  ## Combat-plugin pattern (D-10)

  Register born-disabled in `eclipse_init/1`, then call `enable/1` on combat
  entry and `disable/1` on combat exit. Arming a one-shot on a disabled trigger
  is allowed — the token survives and fires after re-enable (D-08).
  """
  @spec enable(atom()) :: :ok | {:error, :not_found}
  def enable(id), do: enable(id, self())

  @doc """
  Enable a trigger owned by an explicit pid. Returns `:ok` or
  `{:error, :not_found}`.
  """
  @spec enable(atom(), pid()) :: :ok | {:error, :not_found}
  def enable(id, owner) when is_pid(owner) do
    GenServer.call(Eclipse.Middleware.TriggerDispatcher, {:set_enabled, id, owner, true})
  end

  @doc """
  Disable a trigger owned by the calling process. Returns `:ok` or
  `{:error, :not_found}`.

  See `enable/1` for the combat-plugin pattern and the D-08 orthogonality note.
  """
  @spec disable(atom()) :: :ok | {:error, :not_found}
  def disable(id), do: disable(id, self())

  @doc """
  Disable a trigger owned by an explicit pid. Returns `:ok` or
  `{:error, :not_found}`.
  """
  @spec disable(atom(), pid()) :: :ok | {:error, :not_found}
  def disable(id, owner) when is_pid(owner) do
    GenServer.call(Eclipse.Middleware.TriggerDispatcher, {:set_enabled, id, owner, false})
  end

  @doc """
  Enable all triggers and chains owned by the calling process across all six
  direction-tagged buckets. Always returns `:ok` (idempotent — calling when
  everything is already enabled is safe).

  See `enable_all/1` for the explicit-owner form.
  """
  @spec enable_all() :: :ok
  def enable_all, do: enable_all(self())

  @doc """
  Enable all triggers and chains owned by an explicit pid. Always returns `:ok`.
  """
  @spec enable_all(pid()) :: :ok
  def enable_all(owner) when is_pid(owner) do
    GenServer.call(Eclipse.Middleware.TriggerDispatcher, {:set_enabled_all, owner, true})
  end

  @doc """
  Disable all triggers and chains owned by the calling process across all six
  direction-tagged buckets. Always returns `:ok` (idempotent).

  Call at coarse-grained transitions (combat entry/exit), NOT per combat tick
  (T-06.2-04-D1 — calling at tick frequency can saturate the dispatcher mailbox).
  """
  @spec disable_all() :: :ok
  def disable_all, do: disable_all(self())

  @doc """
  Disable all triggers and chains owned by an explicit pid. Always returns `:ok`.
  """
  @spec disable_all(pid()) :: :ok
  def disable_all(owner) when is_pid(owner) do
    GenServer.call(Eclipse.Middleware.TriggerDispatcher, {:set_enabled_all, owner, false})
  end

  @doc """
  Arm a single-fire gag effect on a trigger owned by the calling process.
  The next matching segment applies `:gag` semantics (segment is suppressed),
  then the trigger atomically reverts to its original effect.

  Returns `:ok | {:error, :not_found | :incompatible_with_conditional | :requires_length_1}`
  (D-09 locked error set — no `:disabled` tag).

  **Targets** (D-15 + D-18): arms both `%Eclipse.Trigger{}` rows registered via
  `register/1` AND length-1 chain markers registered via `register_chain/1` or
  the `oc_match` DSL. Length-N chains (step_count > 1) return
  `{:error, :requires_length_1}`.

  **Arming on a disabled trigger is allowed** (D-08) — the token survives and
  fires after `enable/1`.

  **Last-call-wins**: calling `gag_once/1` again before any match replaces the
  pending kind but preserves `original_effect` from the FIRST arm.

  **Declarative DSL**: `:gag_once` is runtime-only. The `oc_match` macro
  rejects `:gag_once` as a positional flag or spec-opt with a CompileError
  pointing here (Req 10 — Plan 05).
  """
  @spec gag_once(atom()) ::
          :ok | {:error, :not_found | :incompatible_with_conditional | :requires_length_1}
  def gag_once(id), do: gag_once(id, self())

  @doc """
  Arm a single-fire gag effect on a trigger owned by an explicit pid.
  See `gag_once/1` for full semantics.
  """
  @spec gag_once(atom(), pid()) ::
          :ok | {:error, :not_found | :incompatible_with_conditional | :requires_length_1}
  def gag_once(id, owner) when is_pid(owner) do
    GenServer.call(Eclipse.Middleware.TriggerDispatcher, {:arm_one_shot, id, owner, :gag_once})
  end

  @doc """
  Arm a single-fire replace effect on a trigger owned by the calling process.
  `value_or_fun` is either a binary literal (the replacement text) or a
  `(captures, seg) -> binary()` closure. The next matching segment applies
  `{:replace, value_or_fun}` semantics, then the trigger reverts.

  Returns `:ok | {:error, :not_found | :incompatible_with_conditional | :requires_length_1}`
  (D-09 locked error set).

  See `gag_once/1` for the full target + last-call-wins + D-08 notes.
  The closure runs on the connection hot path — keep it pure (no IO, no
  `GenServer.call`). See the hot-path warning in the module doc.
  """
  @spec replace_once(atom(), binary() | (list(), Eclipse.Segment.t() -> binary())) ::
          :ok | {:error, :not_found | :incompatible_with_conditional | :requires_length_1}
  def replace_once(id, value_or_fun), do: replace_once(id, value_or_fun, self())

  @doc """
  Arm a single-fire replace effect on a trigger owned by an explicit pid.
  See `replace_once/2` for full semantics.
  """
  @spec replace_once(atom(), binary() | (list(), Eclipse.Segment.t() -> binary()), pid()) ::
          :ok | {:error, :not_found | :incompatible_with_conditional | :requires_length_1}
  def replace_once(id, value_or_fun, owner) when is_pid(owner) do
    GenServer.call(
      Eclipse.Middleware.TriggerDispatcher,
      {:arm_one_shot, id, owner, {:replace_once, value_or_fun}}
    )
  end

  @doc """
  Unregister a trigger registered by the calling process. Returns `:ok` or
  `{:error, :not_found}` per D-26.
  """
  @spec unregister(atom()) :: :ok | {:error, :not_found}
  def unregister(id), do: unregister(id, self())

  @doc """
  Unregister a trigger owned by an explicit pid (cross-plugin cleanup).
  Returns `:ok` or `{:error, :not_found}` per D-26.
  """
  @spec unregister(atom(), pid()) :: :ok | {:error, :not_found}
  def unregister(id, owner) when is_pid(owner) do
    GenServer.call(Eclipse.Middleware.TriggerDispatcher, {:unregister, id, owner})
  end

  @doc """
  Update fields on a trigger registered by the calling process. The trigger
  is mutated in place — the dispatcher does NOT call `Process.monitor` again
  (Pitfall 7: monitor leak prevention). If the `:source` or `:direction`
  field changes, the row is moved from its old direction-tagged source-bucket
  table to the new one.

  Returns `:ok` or
  `{:error, :not_found | :invalid_pattern | :invalid_effect | :duplicate}`.

  `:duplicate` (ME-01) flags a cross-bucket `:source`/`:direction` change
  that would collide with an existing `{owner, id}` in the destination
  bucket. The row stays in its original bucket; the caller must
  `unregister/1` + `register/1` with a different id to resolve.
  """
  @spec update(atom(), keyword()) ::
          :ok
          | {:error, :not_found | :invalid_pattern | :invalid_effect | :duplicate}
  def update(id, fields) when is_list(fields) do
    GenServer.call(Eclipse.Middleware.TriggerDispatcher, {:update, id, self(), fields})
  end

  @doc """
  In-path read: returns all triggers registered for the given (direction, source)
  pair. Pure ETS read of exactly ONE direction-tagged source-bucketed table;
  no GenServer hop, no filter walk. Called from
  `Eclipse.Middleware.TriggerDispatcher.process/2`.

  Returns ONLY `%Eclipse.Trigger{}` rows; chain-marker rows are filtered out.
  Plan 04B's `process/2` uses `all_rows_for_source/2` instead to receive both
  Trigger rows AND chain markers (markers route through the cursor advance
  branch, Triggers through the regular dispatch branch).
  """
  @spec all_for_source(:server | :client, :line | :prompt | :gmcp) :: [Eclipse.Trigger.t()]
  def all_for_source(:server, :line), do: read_table(@server_line_table)
  def all_for_source(:server, :prompt), do: read_table(@server_prompt_table)
  def all_for_source(:server, :gmcp), do: read_table(@server_gmcp_table)
  def all_for_source(:client, :line), do: read_table(@client_line_table)
  def all_for_source(:client, :prompt), do: read_table(@client_prompt_table)
  def all_for_source(:client, :gmcp), do: read_table(@client_gmcp_table)

  @doc """
  Plan 04B — in-path read returning BOTH `%Eclipse.Trigger{}` rows AND
  chain-marker maps for the given (direction, source) pair. Used by
  `Eclipse.Middleware.TriggerDispatcher.process/2` to drive both the regular
  trigger dispatch branch and the chain-cursor advance branch in one bucket
  walk. Pure ETS read; no GenServer hop.
  """
  @spec all_rows_for_source(:server | :client, :line | :prompt | :gmcp) :: [
          Eclipse.Trigger.t() | map()
        ]
  def all_rows_for_source(:server, :line), do: read_table_all(@server_line_table)
  def all_rows_for_source(:server, :prompt), do: read_table_all(@server_prompt_table)
  def all_rows_for_source(:server, :gmcp), do: read_table_all(@server_gmcp_table)
  def all_rows_for_source(:client, :line), do: read_table_all(@client_line_table)
  def all_rows_for_source(:client, :prompt), do: read_table_all(@client_prompt_table)
  def all_rows_for_source(:client, :gmcp), do: read_table_all(@client_gmcp_table)

  defp read_table_all(table) do
    case :ets.whereis(table) do
      :undefined ->
        []

      _tid ->
        :ets.foldl(fn {_key, row}, acc -> [row | acc] end, [], table)
    end
  end

  @doc """
  For tests/debugging: dump every registered trigger across all six
  direction-tagged source tables. Pure ETS read.

  IN-01 NOTE: chain markers (`%{__chain__: true}` rows registered via
  `register_chain/1` or `oc_match` DSL) are NOT returned. They live alongside
  `%Eclipse.Trigger{}` rows in the same direction-tagged buckets but are
  filtered out by this function. As a consequence, a user who registers a
  length-1 chain via `oc_match` and then calls `disable/1` will NOT see the
  disabled chain in `list/0` output. For introspection across both kinds,
  read the chain-skeleton table (`:eclipse_chain_skeletons`) directly or
  walk the buckets via `:ets.tab2list/1` (lower-level escape hatch — no
  stable contract).
  """
  @spec list() :: [Eclipse.Trigger.t()]
  def list do
    Enum.flat_map(@all_tables, &read_table/1)
  end

  defp read_table(table) do
    case :ets.whereis(table) do
      :undefined ->
        []

      _tid ->
        :ets.foldl(
          fn
            {_key, %Eclipse.Trigger{} = t}, acc -> [t | acc]
            # Plan 04A — chain-marker rows live alongside Trigger rows in the
            # bucket. They are NOT %Eclipse.Trigger{} so we skip them here;
            # callers that care about chain markers read from the
            # `:eclipse_chain_skeletons` ETS table (HI-02; D-07 hot path).
            {_key, _other}, acc -> acc
          end,
          [],
          table
        )
    end
  end
end
