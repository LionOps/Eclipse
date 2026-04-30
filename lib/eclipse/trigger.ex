defmodule Eclipse.Trigger do
  @moduledoc """
  Trigger record (Phase 05.2 — Req. 7).

  Stored in ETS by `Eclipse.Middleware.TriggerDispatcher`, keyed by
  `{owner_pid, id}` within ONE OF THREE source-bucketed tables
  (`:eclipse_triggers_line` | `:eclipse_triggers_prompt` |
  `:eclipse_triggers_gmcp`) per CONTEXT.md D-23 + REVIEW REVISION
  (Concern #2 — latency budget protection).

  ## Fields

    * `:id`      — unique-per-owner trigger identifier (atom). Auto-derived
                   by the `@trigger` macro for declarative triggers per
                   D-13; supplied explicitly for imperative triggers.
    * `:source`  — one of `:line | :prompt | :gmcp`. Determines which ETS
                   bucket the trigger lives in.
    * `:pattern` — `Regex.t()` for `:line | :prompt`; `binary()` (GMCP
                   package-name prefix) for `:gmcp`. The dispatcher's
                   matcher uses `Regex.run/3` for the regex sources and
                   prefix-with-dot semantics for `:gmcp` (Pitfall 6).
    * `:effect`  — one of `:none | :gag | {:replace, fun}` (where `fun`
                   is `(captures, segment) -> binary()`) | `:conditional`.
                   See `Eclipse.Triggers.@moduledoc` for the `{:replace, fn}`
                   hot-path warning.
    * `:notify`  — pid that receives `{:trigger_match, id, captures, seg}`
                   on match (D-25), AND that the dispatcher
                   `GenServer.call`s for `:conditional` resolution (D-09).
                   For declarative `@trigger`s this is always the plugin's
                   own pid (D-14, not overridable).
    * `:owner`   — pid that owns this trigger record. The dispatcher
                   `Process.monitor`s this pid; owner death triggers
                   automatic cleanup (D-23). For declarative `@trigger`s
                   `owner == notify == self()`.
  """

  @type effect :: :none | :gag | {:replace, term()} | :conditional
  @type source :: :line | :prompt | :gmcp
  @type t :: %__MODULE__{
          id: atom(),
          source: source(),
          pattern: Regex.t() | binary(),
          effect: effect(),
          notify: pid() | nil,
          owner: pid()
        }

  @enforce_keys [:id, :source, :pattern, :owner]
  defstruct id: nil, source: nil, pattern: nil, effect: :none, notify: nil, owner: nil
end
