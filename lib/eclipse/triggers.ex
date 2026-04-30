defmodule Eclipse.Triggers do
  @moduledoc """
  Public API for trigger registration. Backed by ETS tables owned by
  `Eclipse.Middleware.TriggerDispatcher`; auto-cleanup via `Process.monitor`.

  Per CONTEXT.md D-23: triggers are keyed by `{owner_pid, id}` within their
  source-bucket. Cross-plugin id collisions are impossible by construction.

  Per CONTEXT.md D-26: tagged-tuple errors —
  `register/1` → `{:ok, id} | {:error, :duplicate | :invalid_pattern | :invalid_effect}`;
  `unregister/1`, `unregister/2`, `update/2` → `:ok | {:error, :not_found}`.

  Per REVIEW REVISION (gemini + opencode Concern #2 — Req. 11 latency budget):
  triggers are stored in **three named tables** — `:eclipse_triggers_line`,
  `:eclipse_triggers_prompt`, `:eclipse_triggers_gmcp` — so `all_for_source/1`
  returns a single bucket without per-event filtering. This eliminates the
  per-segment source filter that a single-table layout would walk even when
  no triggers exist for the segment's source.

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
  """

  @line_table :eclipse_triggers_line
  @prompt_table :eclipse_triggers_prompt
  @gmcp_table :eclipse_triggers_gmcp

  @doc """
  Register a trigger. The owner is taken from the trigger struct (typically
  `self()` — the plugin's own pid for declarative `@trigger` bodies, since
  D-14 fixes `notify == owner == self()` for declarative registration).

  Per REVIEW REVISION: triggers register into ONE OF THREE source-bucketed
  ETS tables. Same-source duplicate `{owner, id}` returns `{:error, :duplicate}`;
  cross-source id collisions are NOT detected (different source = different
  bucket = different table — by design per D-23).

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
          {:ok, atom()} | {:error, :duplicate | :invalid_pattern | :invalid_effect}
  def register(%Eclipse.Trigger{} = trigger) do
    GenServer.call(Eclipse.Middleware.TriggerDispatcher, {:register, trigger})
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
  (Pitfall 7: monitor leak prevention). If the `:source` field changes, the
  row is moved from its old source-bucket table to the new one.

  Returns `:ok` or `{:error, :not_found | :invalid_pattern | :invalid_effect}`.
  """
  @spec update(atom(), keyword()) ::
          :ok | {:error, :not_found | :invalid_pattern | :invalid_effect}
  def update(id, fields) when is_list(fields) do
    GenServer.call(Eclipse.Middleware.TriggerDispatcher, {:update, id, self(), fields})
  end

  @doc """
  In-path read: returns all triggers registered for the given source. Pure
  ETS read of exactly ONE source-bucketed table; no GenServer hop, no filter
  walk (REVIEW REVISION — Concern #2 latency budget protection). Called from
  `Eclipse.Middleware.TriggerDispatcher.process/2`.
  """
  @spec all_for_source(:line | :prompt | :gmcp) :: [Eclipse.Trigger.t()]
  def all_for_source(:line), do: read_table(@line_table)
  def all_for_source(:prompt), do: read_table(@prompt_table)
  def all_for_source(:gmcp), do: read_table(@gmcp_table)

  @doc """
  For tests/debugging: dump every registered trigger across all three source
  tables. Pure ETS read.
  """
  @spec list() :: [Eclipse.Trigger.t()]
  def list do
    read_table(@line_table) ++ read_table(@prompt_table) ++ read_table(@gmcp_table)
  end

  defp read_table(table) do
    case :ets.whereis(table) do
      :undefined ->
        []

      _tid ->
        :ets.foldl(fn {_key, %Eclipse.Trigger{} = t}, acc -> [t | acc] end, [], table)
    end
  end
end
