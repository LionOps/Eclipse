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

  Phase 6.2 — runtime lifecycle (enabled) and one-shot effect stash
  (original_effect) fields added per SPEC Reqs 1 + 6. Defaults preserve
  pre-6.2 semantics (every row enabled; no one-shot pending).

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
    * `:enabled` — boolean lifecycle flag (Phase 6.2 SPEC Req 1). Default
                   `true`. When `false`, the hot-path bucket walk skips this
                   row — no effect applied, no notify sent. Flipped via
                   `Eclipse.Triggers.enable/1,2` and `disable/1,2`. NOT in
                   `@enforce_keys` — existing construction sites compile
                   unchanged.
    * `:original_effect` — stash slot for one-shot effect arming (Phase 6.2
                           SPEC Req 6). Default `nil` (no one-shot pending).
                           Set by `Eclipse.Triggers.gag_once/1,2` and
                           `replace_once/2,3`; cleared atomically after the
                           one-shot match fires. NOT in `@enforce_keys`. NOT
                           added to `%Eclipse.Chain{}` (length-1 only per
                           SPEC Req 11 / D-18).
  """

  @type direction :: :server | :client
  @type effect ::
          :none
          | :gag
          | {:replace, (list(), Eclipse.Segment.t() -> binary())}
          | :conditional
          | :gag_once
          | {:replace_once, binary() | (list(), Eclipse.Segment.t() -> binary())}
  @type source :: :line | :prompt | :gmcp
  @type t :: %__MODULE__{
          id: atom(),
          source: source(),
          pattern: Regex.t() | binary(),
          effect: effect(),
          notify: pid() | nil,
          owner: pid(),
          direction: direction(),
          enabled: boolean(),
          original_effect: nil | effect()
        }

  @enforce_keys [:id, :source, :pattern, :owner]
  defstruct id: nil,
            source: nil,
            pattern: nil,
            effect: :none,
            notify: nil,
            owner: nil,
            direction: :server,
            enabled: true,
            original_effect: nil
end
