defmodule Eclipse.Trigger do
  @moduledoc """
  Trigger record (Phase 05.2 — Req. 7; Phase 6 Plan 04A — bidirectional).

  Stored in ETS by `Eclipse.Middleware.TriggerDispatcher`, keyed by
  `{owner_pid, id}` within ONE OF SIX direction-tagged source-bucketed
  tables — `:eclipse_triggers_server_line`,
  `:eclipse_triggers_server_prompt`, `:eclipse_triggers_server_gmcp`,
  `:eclipse_triggers_client_line`, `:eclipse_triggers_client_prompt`,
  `:eclipse_triggers_client_gmcp` — per CONTEXT.md D-23 + REVIEW REVISION
  (Concern #2 — latency budget protection) + Phase 6 D-04 + D-05.

  ## Fields

    * `:id`      — unique-per-owner trigger identifier (atom). Auto-derived
                   by the `@trigger` macro for declarative triggers per
                   D-13; supplied explicitly for imperative triggers.
    * `:source`  — one of `:line | :prompt | :gmcp`. Combined with
                   `:direction` it selects which of the six ETS buckets
                   the trigger lives in.
    * `:pattern` — `Regex.t()` for `:line | :prompt`; `binary()` (GMCP
                   package-name prefix) for `:gmcp`. The dispatcher's
                   matcher uses `Regex.run/3` for the regex sources and
                   prefix-with-dot semantics for `:gmcp` (Pitfall 6).
    * `:effect`  — one of `:none | :gag | {:replace, fun}` (where `fun`
                   is `(captures, segment) -> binary()`) | `:conditional`.
                   See `Eclipse.Triggers.@moduledoc` for the `{:replace, fn}`
                   hot-path warning.
    * `:notify`  — pid that receives `{:trigger_match, id, captures, seg, conn_pid}`
                   on match (D-25), AND that the dispatcher
                   `GenServer.call`s for `:conditional` resolution (D-09).
                   For declarative `@trigger`s this is always the plugin's
                   own pid (D-14, not overridable).
    * `:owner`   — pid that owns this trigger record. The dispatcher
                   `Process.monitor`s this pid; owner death triggers
                   automatic cleanup (D-23). For declarative `@trigger`s
                   `owner == notify == self()`.
    * `:direction` — one of `:server | :client`. Default `:server`. Determines
                     which direction-tagged ETS bucket the trigger lives in
                     (Phase 6 D-05; Plan 04 splits `:eclipse_triggers_*` into
                     6 direction-tagged buckets). `match` produces direction
                     `:server`; `@eclipse_alias` produces direction `:client`
                     (Plan 05 macros; WR-08 renamed from `@alias`). NOT in
                     `@enforce_keys` — the default preserves 5.2 caller
                     compatibility.
  """

  @type direction :: :server | :client
  @type effect :: :none | :gag | {:replace, term()} | :conditional
  @type source :: :line | :prompt | :gmcp
  @type t :: %__MODULE__{
          id: atom(),
          source: source(),
          pattern: Regex.t() | binary(),
          effect: effect(),
          notify: pid() | nil,
          owner: pid(),
          direction: direction()
        }

  @enforce_keys [:id, :source, :pattern, :owner]
  defstruct id: nil,
            source: nil,
            pattern: nil,
            effect: :none,
            notify: nil,
            owner: nil,
            direction: :server
end
