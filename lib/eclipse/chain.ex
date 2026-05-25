defmodule Eclipse.Chain do
  @moduledoc """
  Chain skeleton record (Phase 06 — D-01).

  Phase 6.2 — chain enabled field added per SPEC Req 1. Default true
  preserves pre-6.2 semantics (every chain dispatched).

  The compile-time `__before_compile__` pass in `Eclipse.Plugin` (Plan 05)
  materializes one `%Eclipse.Chain{}` per `match`-rooted decorator group
  and registers it via `Eclipse.Triggers.register_chain/1` (Plan 04).
  Skeletons live in the `:eclipse_chain_skeletons` ETS table (HI-02)
  keyed by `{owner_pid, id}`; per-`{conn_pid, owner_pid, id}` runtime cursor
  state lives in the `:eclipse_chain_cursors` ETS table (D-01 hot-path
  `:ets.update_element/3`).

  Per Plan 04B's unified registration shape, ALL chains (length-1 AND
  length-N) write a chain-marker map into the appropriate direction-tagged
  bucket — see `Eclipse.Middleware.TriggerDispatcher.insert_chain_row/3`.
  Length-1 chains complete inline in the bucket walk (`apply_trigger/4`'s
  `__chain__: true` clause) via `D-03` fast path — no cursor row written.
  Length-N chains write a cursor row on first-step match and advance it
  in the cursor walk (D-01) until the terminator step fires.

  ## Fields

    * `:id`             — unique-per-owner chain identifier (atom). Auto-derived
                          by the `match` macro suite (Plan 05) from the handler
                          function name (single chain per def: bare name; multiple
                          chains per def: `:<name>_<n>`).
    * `:owner`          — pid that owns the chain (the plugin's own pid for
                          declarative chains).
    * `:direction`      — `:server | :client`. Direction is a
                          POSITIONAL FLAG on the root `match` step
                          (`match SPEC, :client, ...` registers a client-direction
                          chain — replaces the retired `@eclipse_alias`).
                          Chains are direction-uniform (D-05).
    * `:steps`          — ordered list of `step()` maps. `length(steps) ==
                          step_count`.
    * `:step_count`     — denormalized step count for the D-03 length-1
                          fast-path branch in `TriggerDispatcher.process/2`.
    * `:effect`         — `:none | :gag | {:replace, fun} | :conditional`.
                          Applied ONLY on terminator-step match (Req. 4).
    * `:reset_on_prompt`— `true` for `:line`/`:prompt`-rooted chains
                          (default); `false` for `:gmcp`-rooted chains
                          (GMCP never sees prompts so the field is moot).
                          Overridable per-chain via `match {... reset_on_prompt: ...}`.
                          Phase 6.x prompt-as-flush — when `true`, a prompt
                          boundary FIRES the chain handler with whatever
                          frames have accumulated before clearing the cursor
                          (instead of clearing silently). `:conditional`
                          chains never flush on prompt — they require the
                          synchronous resolver path that prompt-boundary
                          fire can't provide.
    * `:handler_fn`     — function name (atom) to dispatch to on chain completion.
    * `:notify`         — pid that receives `{:trigger_match, id, captures, seg, conn_pid}`
                          (D-09); always the plugin's own pid for declarative chains.
    * `:cancel_on`      — list of cancel-pattern step maps (Phase 6.1 SPEC Req. 1).
                          Each entry shape: `%{source: src, pattern: pat, modifiers: %{}}`
                          — mirrors a step's match-eligible shape minus modifiers/
                          effect_declared/as. `:modifiers` is present-but-empty for
                          cancel patterns. Default `[]` (no cancel patterns). Empty
                          list means the chain only completes on terminator-step match
                          or `reset_on_prompt` flush. Multiple entries OR together
                          (any match cancels the cursor). cancel_on requires a
                          length-N chain — declaring it on a length-1 chain raises
                          `CompileError` at validate_chain!/2. Wiring this field
                          into runtime cursor evaluation is Plan 04's job.
    * `:timeout`        — total chain timeout in ms (Phase 6.1 SPEC Req. 6) or `nil`.
                          Armed on cursor write; fires `{:chain_cancelled, id, :absolute_timeout}`
                          to `:notify` when elapsed if the cursor has not advanced
                          past the terminator. `:infinity` at the DSL surface is
                          normalized to `nil` here (disabled). Validation rules:
                          length-N only (length-1 chains raise CompileError); positive
                          integer or `:infinity` or omitted; not co-disabled with
                          `idle_timeout` when `reset_on_prompt: false` (D-01 new class).
                          Default `nil`. Runtime arming lands in Plan 05.
    * `:idle_timeout`   — per-frame idle timeout in ms (Phase 6.1 SPEC Req. 7) or `nil`.
                          Armed on every frame-advance (including initial cursor
                          write) and re-armed on each subsequent advance; fires
                          `{:chain_cancelled, id, :idle_timeout}` to `:notify` if the
                          cursor doesn't advance within the window. Implicit 10_000
                          default for any chain with `reset_on_prompt: false` (D-01;
                          including all `:gmcp`-rooted chains by default). `:infinity`
                          normalized to `nil`. Length-N only. Runtime arming lands
                          in Plan 05.
    * `:enabled`        — boolean lifecycle flag (Phase 6.2 SPEC Req 1). Default `true`.
                          When `false`, the hot-path bucket walk skips this chain's
                          marker row — no cursor started, no effect applied. Flipped via
                          `Eclipse.Triggers.enable/1,2` and `disable/1,2`. NOT in
                          `@enforce_keys`. NOT `original_effect` — that field lives on
                          `%Eclipse.Trigger{}` only (SPEC Req 6 / D-18).
  """

  @type step :: %{
          source: :line | :prompt | :gmcp,
          pattern: Regex.t() | binary(),
          modifiers: %{
            optional(:repeating) => boolean(),
            optional(:multimatch) => [atom()],
            optional(:context) => map()
          }
        }

  @type t :: %__MODULE__{
          id: atom(),
          owner: pid(),
          direction: :server | :client,
          steps: [step()],
          step_count: pos_integer(),
          effect: :none | :gag | {:replace, term()} | :conditional,
          reset_on_prompt: boolean(),
          handler_fn: atom(),
          notify: pid() | nil,
          # Phase 6.1 — chain-level controls. See @moduledoc "Fields" for semantics.
          # `:cancel_on` entries share the step() shape minus modifiers/effect_declared/
          # as. timer fields are nullable (nil == "disabled / not armed").
          cancel_on: [step()],
          timeout: pos_integer() | nil,
          idle_timeout: pos_integer() | nil,
          # Phase 6.2 — lifecycle flag (SPEC Req 1). NOT in @enforce_keys.
          enabled: boolean()
        }

  @enforce_keys [
    :id,
    :owner,
    :direction,
    :steps,
    :step_count,
    :effect,
    :reset_on_prompt,
    :handler_fn
  ]
  # Phase 6.1 — three new fields with defaults so existing imperative callers
  # of `Eclipse.Triggers.register_chain/1` (and any direct `%Eclipse.Chain{...}`
  # construction sites) keep compiling without back-compat shims. Mixed-form
  # defstruct: bare atoms become nil-default, keyword pairs carry explicit
  # defaults.
  defstruct [
    :id,
    :owner,
    :direction,
    :steps,
    :step_count,
    :effect,
    :reset_on_prompt,
    :handler_fn,
    :notify,
    cancel_on: [],
    timeout: nil,
    idle_timeout: nil,
    # Phase 6.2 — lifecycle flag (SPEC Req 1; D-18: NOT original_effect)
    enabled: true
  ]
end
