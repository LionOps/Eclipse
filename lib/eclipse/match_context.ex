defmodule Eclipse.MatchContext do
  require Logger

  @moduledoc """
  Per-chain capture accumulator (Phase 06 — Reqs 1-3; Task 2 amendment).

  A match-context structure
  (`the reference implementation`), with a step-keyed
  `:merged` shape for presence-based pattern matching on optional steps.

  Always passed to chain handlers as the `captures` arg in the new arity-4
  shape `(captures, seg, conn_pid, state)` — uniform for length-1 and
  length-N chains (per CONTEXT.md Discretion). Length-1 chains receive a
  single-frame MatchContext rather than a bare list-of-strings.

  ## Fields

    * `:frames`     — list of `%Eclipse.MatchContext.Frame{}` in declaration
                      order (NOT reversed). One frame per matched chain step.
    * `:merged`     — step-keyed map of accumulated kwargs/captures:
                      `%{step_name => %{capture_key => value | [values_for_multimatch]}}`.
                      Inner submap follows last-wins for non-multimatch keys
                      and list-append for multimatch keys (the same rule as
                      pre-amendment, just nested INSIDE the step's submap).
                      Optional steps that didn't match are simply absent from
                      `merged` — no nil entry, no empty submap.
                      Steps with positional-list captures (regex without named
                      groups) do NOT enter `merged` — the step's submap is
                      absent and authors who want positional captures should
                      pattern-match on `frame.captures`.
    * `:multimatch` — ordered list of atom keys that should accumulate (vs.
                      overwrite). Union of all `multimatch_keys` passed across
                      `add_frame/3` calls; no duplicates.

  ## Step name semantics (Task 2 amendment)

  Step names are atoms. Authors override via the `as:` modifier in the spec
  keyword list (`then_maybe {:line, ~r/.../, as: :collapse}`). When omitted,
  the macro auto-derives names in declaration order:

    * First step (always `match`): `:match`.
    * Subsequent steps: `:then_1`, `:then_maybe_1`, `:then_2`, `:then_maybe_2`,
      ... counted independently per kind.

  The dispatcher writes the step name onto each Frame at construction time
  (`Frame{step: step_name, ...}`); `add_frame/3` reads `frame.step` to choose
  the merged-key under which to write the captures.
  """

  defmodule Frame do
    @moduledoc """
    One matched chain step. `step_index` is 1-based (1 for the `match` root,
    2 for the first `then`, etc.) and remains the cursor's progress marker.

    Task 2 amendment adds `:step` — an atom step-name identifier (e.g. `:match`,
    `:then_1`, or an `as:`-overridden name like `:collapse`). The dispatcher
    threads `step.step_name` from the runtime step map into this field at
    Frame construction time. `add_frame/3` reads it to choose the merged-key.

    `:context` is the optional `context: %{...}` map from the step's keyword
    form (D-03 step modifier in `Eclipse.Chain.step()`); nil when the step
    had no `context:` tag.
    """

    @type t :: %__MODULE__{
            step_index: pos_integer(),
            step: atom() | nil,
            captures: map() | [binary()],
            raw_text: binary() | nil,
            stripped_text: binary() | nil,
            context: map() | nil
          }

    @enforce_keys [:step_index, :captures, :raw_text]
    defstruct [:step_index, :step, :captures, :raw_text, :stripped_text, :context]
  end

  @type t :: %__MODULE__{
          frames: [Frame.t()],
          merged: %{optional(atom()) => map()},
          multimatch: [atom()]
        }

  # Note: NO @enforce_keys on the outer struct. The plan's <behavior> requires
  # `%Eclipse.MatchContext{}` (fresh, no args) to work as the empty initial
  # value; `@enforce_keys` would override the defstruct defaults and force
  # explicit construction. Defaults below make all three fields the canonical
  # empty values. Frame keeps @enforce_keys because frames have no meaningful
  # defaults (step_index/captures/raw_text are always supplied; :step nullable
  # for tests that construct frames directly without a step name — production
  # paths via the dispatcher always set it).
  defstruct frames: [], merged: %{}, multimatch: []

  @doc """
  Append a frame to the context. Multimatch keys (atoms in `multimatch_keys`)
  collect into ordered lists INSIDE the step's submap; other keys overwrite
  last-wins INSIDE the step's submap. The step name comes from `frame.step`.

  Frames with positional-list captures (regex without named groups) do not
  contribute a merged entry — only named-map captures get a submap.
  """
  @spec add_frame(t(), Frame.t(), [atom()]) :: t()
  def add_frame(%__MODULE__{} = ctx, %Frame{} = frame, multimatch_keys \\ [])
      when is_list(multimatch_keys) do
    new_merged = merge_into_step(ctx.merged, frame.step, frame.captures, multimatch_keys)
    new_multi = ctx.multimatch ++ (multimatch_keys -- ctx.multimatch)
    %{ctx | frames: ctx.frames ++ [frame], merged: new_merged, multimatch: new_multi}
  end

  # Positional list captures (regex with no named groups) — these live on the
  # frame's :captures field but are NOT merged into the cumulative :merged map
  # because they have no key. Plugin authors who want positional captures
  # should pattern-match on `frame.captures` (a list of strings), not
  # `merged`. Multimatch keys are ignored for positional captures. The step's
  # submap is therefore ABSENT from merged — handlers using presence-based
  # pattern matching on optional steps still work cleanly. Match this clause
  # FIRST so list-captures with a nil step name don't fall through to the
  # nil-step defensive branch below.
  defp merge_into_step(merged, _step_name, captures, _mm_keys) when is_list(captures), do: merged

  # Defensive: a frame with a nil step (test constructions only — production
  # paths always set it) is a no-op for merged. Tests that build a Frame
  # without a :step field shouldn't produce merged entries. Production
  # always sets :step via the dispatcher.
  #
  # WR-11 — log loudly if this branch is ever hit with non-list captures.
  # The discard is correct for tests, but if a production registration path
  # ever drifts `step_name` to nil, captures would silently disappear with
  # no signal. The log makes regressions loud without changing behavior.
  defp merge_into_step(merged, nil, new_captures, _mm_keys) do
    Logger.warning(
      "Eclipse.MatchContext.add_frame received Frame with nil :step and " <>
        "captures #{inspect(new_captures)} — captures discarded. " <>
        "If this is production code, the dispatcher's step-name " <>
        "assignment regressed; if it's a test, set :step on the Frame."
    )

    merged
  end

  # Named-map captures: write/merge under the step's submap. The submap is
  # created lazily on first frame for that step name; subsequent frames for
  # the same step (e.g. repeating: true) merge into the existing submap with
  # the same multimatch / last-wins rules as the pre-PR-18 flat shape.
  defp merge_into_step(merged, step_name, new_captures, mm_keys)
       when is_atom(step_name) and is_map(new_captures) do
    existing = Map.get(merged, step_name, %{})
    updated = merge_captures(existing, new_captures, mm_keys)
    Map.put(merged, step_name, updated)
  end

  defp merge_captures(merged, new_captures, mm_keys) when is_map(new_captures) do
    Enum.reduce(new_captures, merged, fn {k, v}, acc ->
      if k in mm_keys do
        Map.update(acc, k, [v], &(&1 ++ [v]))
      else
        Map.put(acc, k, v)
      end
    end)
  end
end
