defmodule Eclipse.Middleware.TriggerDispatcher.ChainRunner do
  @moduledoc false
  # Phase 6 Plan 04B — chain cursor state machine, chain-effect application,
  # and prompt-boundary flush. Extracted from Eclipse.Middleware.TriggerDispatcher
  # in quick task 260506-1ix. NO behavior change: every clause is verbatim
  # from the parent module, with cursor + cursor-index ETS table names
  # threaded as function arguments instead of compile-time module attributes
  # (the canonical attribute names live on TriggerDispatcher and the table
  # atoms are passed in from process/2).
  #
  # The @conditional_timeout (50ms) value is also defined on TriggerDispatcher
  # as the single source of truth; it is inlined here as a literal `50` (the
  # value is fixed by D-21 and is not threaded through the cursor walk arg
  # chain because doing so would require plumbing it through every cursor
  # function for a constant whose value is owned by the dispatcher's contract).
  #
  # Hot-path invariants preserved (see TriggerDispatcher @moduledoc):
  #   D-01 — inline ETS cursor write before GS cast
  #   D-03 — length-1 fast path: complete inline, no cursor write
  #   D-09 — 5-tuple notify envelope {:trigger_match, id, captures, seg, conn_pid}
  #   M-1  — 3-case @then_maybe state machine
  #   M-3  — bounded cursor walk via per-conn cursor_index
  #   WR-04 — :conditional notify suppression (synchronous resolver IS the notification)
  #   WR-05 — acc_seg threading so terminator-step :replace composes with bucket-walk mutations

  require Logger

  # Phase 6.2: alias for cross-module calls (revert_one_shot + table_for_direction_source).
  alias Eclipse.Middleware.TriggerDispatcher, as: TriggerDispatcher

  # The conditional resolver call timeout (50ms — D-21) is owned by
  # TriggerDispatcher's `@conditional_timeout` attribute. Inlined here as a
  # bare literal so the canonical attribute lives in exactly one module per
  # the quick-task constraint; if the dispatcher's value changes, change the
  # `50` in `apply_chain_effect_conditional/3` below to match.

  # Returns the segment after applying any length-1 chain-completion effect.
  # Length-N chains return `acc` unchanged (cursor written via cast — completion
  # waits for terminator-step match).
  def maybe_start_chain(
        marker,
        acc,
        seg,
        conn_pid,
        cursor_table,
        cursor_index_table,
        chain_skeletons_table
      ) do
    chain_id = marker.chain_id

    case match_chain_step(marker.source, marker.pattern, seg) do
      {:match, captures, raw, stripped} ->
        chain = lookup_skeleton({marker.owner, chain_id}, chain_skeletons_table)

        if chain do
          first_step = hd(chain.steps)

          frame =
            build_frame(1, captures, raw, stripped, first_step)

          ctx =
            Eclipse.MatchContext.add_frame(
              %Eclipse.MatchContext{},
              frame,
              multimatch_keys(first_step)
            )

          if chain.step_count == 1 do
            # D-03 fast path: terminator IS the only step. Apply effect,
            # notify, no cursor write. conn_pid stays free of monitor traffic.
            # For :conditional chains the synchronous resolver IS the
            # notification (WR-04 suppression — no async :trigger_match cast).
            #
            # Phase 6.2 D-15/D-18 correction: for length-1 chains, the marker's
            # LIVE effect may differ from the skeleton's registration-time effect
            # (e.g. after gag_once/replace_once is armed, the marker has :gag_once
            # while the skeleton retains the original effect per D-18). Use the
            # marker's current effect so one-shots arm/revert correctly without
            # skeleton mutation. The skeleton's effect is only used as the fallback
            # when the marker's effect matches the skeleton (no arming has occurred).
            effective_chain =
              if Map.get(marker, :effect) != chain.effect do
                %{chain | effect: Map.get(marker, :effect, chain.effect)}
              else
                chain
              end

            {out_seg, notify?} = apply_chain_effect_with_notify_flag(effective_chain, ctx, acc)
            if notify?, do: notify_chain(effective_chain, ctx, out_seg, conn_pid)
            out_seg
          else
            # D-01 hot path: write the cursor row AND the cursor-index entry
            # inline to the public ETS tables so subsequent process/2 calls
            # see them immediately. The cast then serializes the GS-state
            # update (conn monitor reference, cursor_count). ETS write is
            # the source of truth for the cursor walk; GS state is for
            # cleanup paths.
            #
            # The cursor stores step_index=2 (the next step to match), with the
            # step-1 frame already in `ctx`. This prevents the cursor walk in
            # the SAME process/2 call from re-matching step 1 against the same
            # segment (which would create a duplicate step-1 frame).
            #
            # HI-03 — cursor-index ETS row is `{{conn_pid, owner, chain_id}}`
            # (key-only `ordered_set`). Single-key insert; no read-modify-
            # write of a MapSet payload, so no cross-process race window.
            key = {conn_pid, marker.owner, chain_id}

            # Phase 6.1 SPEC Req. 6/7/11 — arm absolute + idle timers BEFORE
            # the cursor insert so the slot tuples are written atomically with
            # the rest of the row. Slot 4 holds the deadline tuple, slot 5 the
            # idle tuple; each is `{corr_ref, sa_ref} | nil` where
            #
            #   * `corr_ref` is a `make_ref/0` correlation token embedded in
            #     the timer-fire message body — used by the dispatcher's
            #     `:cursor_timeout` handler to detect stale-after-re-arm /
            #     stale-after-delete messages (Req. 11 race contract). The
            #     correlation token MUST be generated BEFORE `send_after/3`
            #     because the message body has to be composed before the
            #     scheduler accepts it; `Process.send_after/3`'s returned ref
            #     is therefore unsuitable as the correlation token (see
            #     rejected Option A in Plan 05 SUMMARY notes).
            #
            #   * `sa_ref` is `Process.send_after/3`'s returned ref — used
            #     SOLELY for `Process.cancel_timer/1` on delete paths
            #     (`delete_cursor/2`, `match_delete_with_timer_cancel/2`,
            #     and `update_cursor/7`'s re-arm branch).
            #
            # Plan 03 writes `nil` to both slots; Plan 05 makes the slots
            # observably tuple-shaped via `arm_*_if_set/2`.
            deadline_slot = arm_deadline_if_set(chain && chain.timeout, key)
            idle_slot = arm_idle_if_set(chain && chain.idle_timeout, key)

            # Gap Closure 2026-05-11 (BL-02 fix per Decision G-01) — slot 6 caches
            # `chain.notify` at cursor-insert time so the dispatcher's :cursor_timeout
            # handler can emit {:chain_cancelled, chain_id, reason} without
            # re-reading the chain skeleton. Closes the BL-02 race window where a
            # concurrent owner-:DOWN sweep could drop the skeleton between the
            # timer fire and the notification. `chain.notify` may be nil for
            # imperatively-registered chains; the dispatcher's is_pid guard at the
            # emission site preserves the existing notify-nil no-op semantics.
            if :ets.insert_new(
                 cursor_table,
                 {key, 2, ctx, deadline_slot, idle_slot, chain.notify}
               ) do
              :ets.insert(cursor_index_table, {key})

              GenServer.cast(
                Eclipse.Middleware.TriggerDispatcher,
                {:cursor_started, marker, conn_pid, ctx}
              )
            else
              # Rare losers-of-the-race-on-insert_new: cancel the timers we
              # speculatively armed so they don't fire against a phantom
              # key. Best-effort per `Process.cancel_timer/1` semantics; if
              # cancellation loses (message already in mailbox), the
              # dispatcher's `:cursor_timeout` handler drops on the `[]`
              # arm of the slot lookup.
              _ =
                case deadline_slot do
                  {_corr, sa_ref} when is_reference(sa_ref) -> Process.cancel_timer(sa_ref)
                  nil -> :ok
                end

              _ =
                case idle_slot do
                  {_corr, sa_ref} when is_reference(sa_ref) -> Process.cancel_timer(sa_ref)
                  nil -> :ok
                end
            end

            acc
          end
        else
          # Phase 6.2 D-15 nil-skeleton fallback for length-1 one-shot markers.
          # When marker.step_count == 1 and no skeleton is registered (e.g.
          # test-direct-inserted markers), apply the one-shot effect directly
          # from the marker and notify. This path is equivalent to apply_trigger/4
          # for %Eclipse.Trigger{} structs — the marker carries all needed runtime
          # state (effect, original_effect, notify). Production chains registered
          # via register_chain/1 always have a skeleton so this branch is a
          # test/recovery path only.
          if marker.step_count == 1 do
            # Build a minimal ctx from the match data for notification shape.
            step_info = %{
              source: marker.source,
              pattern: marker.pattern,
              modifiers: Map.get(marker, :modifiers, %{}),
              kind: :match,
              step_name: :match
            }

            frame = build_frame(1, captures, raw, stripped, step_info)

            ctx =
              Eclipse.MatchContext.add_frame(
                %Eclipse.MatchContext{},
                frame,
                multimatch_keys(step_info)
              )

            out_seg =
              apply_chain_effect_from_marker_with_revert(marker, chain_id, ctx, acc)

            if is_pid(marker.notify) do
              send(marker.notify, {:trigger_match, chain_id, ctx, out_seg, conn_pid})
            end

            out_seg
          else
            acc
          end
        end

      :nomatch ->
        acc
    end
  end

  # M-1 state machine. The 3 cases (match-advance / skip-on-no-match-via-next /
  # hold) are explicit here per REVIEWS M-1 acceptance.
  #
  # WR-05: `seg` is the ORIGINAL incoming segment (pre-mutation by the bucket
  # walk) — used for match_chain_step decisions so that a `:replace` effect
  # from an earlier trigger in the SAME process/2 call cannot change what
  # subsequent cursor steps see (mirrors the bucket walk's match-against-seg /
  # accumulate-into-acc invariant on lines 145-158). `acc_seg` is the
  # effect-accumulated segment — passed to complete_chain so a terminator-step
  # `{:replace, fn}` composes with prior mutations instead of clobbering them.
  # Phase 6.1 D-04 — arity-10 signature. The trailing args `old_idle_slot`
  # and `idle_timeout_ms` thread the idle-re-arm inputs down through
  # advance_normal / handle_step_advance into update_cursor/7. Both values
  # are load-bearing: `old_idle_slot` is the `{correlation_ref,
  # send_after_ref} | nil` to cancel on real step advance, and
  # `idle_timeout_ms` is the per-chain re-arm window read from the
  # skeleton.
  def advance_cursor(
        cursor_key,
        step_index,
        ctx,
        chain,
        seg,
        acc_seg,
        conn_pid,
        cursor_table,
        old_idle_slot,
        idle_timeout_ms
      ) do
    step = Enum.at(chain.steps, step_index - 1)

    if Map.get(step, :kind) == :then_maybe do
      next_step = Enum.at(chain.steps, step_index)

      advance_then_maybe(
        cursor_key,
        step_index,
        ctx,
        chain,
        step,
        next_step,
        seg,
        acc_seg,
        conn_pid,
        cursor_table,
        old_idle_slot,
        idle_timeout_ms
      )
    else
      advance_normal(
        cursor_key,
        step_index,
        ctx,
        chain,
        step,
        seg,
        acc_seg,
        conn_pid,
        cursor_table,
        old_idle_slot,
        idle_timeout_ms
      )
    end
  end

  def advance_normal(
        cursor_key,
        step_index,
        ctx,
        chain,
        step,
        seg,
        acc_seg,
        conn_pid,
        cursor_table,
        old_idle_slot,
        idle_timeout_ms
      ) do
    case match_chain_step(step.source, step.pattern, seg) do
      {:match, captures, raw, stripped} ->
        frame = build_frame(step_index, captures, raw, stripped, step)
        new_ctx = Eclipse.MatchContext.add_frame(ctx, frame, multimatch_keys(step))

        handle_step_advance(
          cursor_key,
          step,
          step_index,
          new_ctx,
          chain,
          acc_seg,
          conn_pid,
          cursor_table,
          old_idle_slot,
          idle_timeout_ms
        )

      :nomatch ->
        # Repeating step + non-match: hand off to the NEXT step (the repeating
        # phase ends; if next matches THIS segment, advance past both — same
        # idea as @then_maybe Case 2 but for `repeating: true` regular steps).
        # Non-repeating step + non-match: hold cursor unchanged for the next
        # segment.
        if Map.get(step.modifiers, :repeating) == true do
          handoff_to_next_step(
            cursor_key,
            step_index,
            ctx,
            chain,
            seg,
            acc_seg,
            conn_pid,
            cursor_table,
            old_idle_slot,
            idle_timeout_ms
          )
        else
          acc_seg
        end
    end
  end

  def handoff_to_next_step(
        cursor_key,
        step_index,
        ctx,
        chain,
        seg,
        acc_seg,
        conn_pid,
        cursor_table,
        old_idle_slot,
        idle_timeout_ms
      ) do
    # Note: advance_cursor/10 only computes `next_step` for the :then_maybe
    # branch — the :normal branch (which routes here on a repeating-step
    # non-match) doesn't need next_step until handoff actually happens, so we
    # compute it locally rather than thread an unused binding through every
    # advance_normal/handle_step_advance call.
    next_step = Enum.at(chain.steps, step_index)

    if is_nil(next_step) do
      # Repeating step at terminator position — no next step to hand off to.
      # Hold cursor; chain only completes via prompt-reset OR if the repeating
      # step itself eventually matches enough times. For v1 this means a
      # terminator-position repeating step holds open until prompt reset.
      acc_seg
    else
      case match_chain_step(next_step.source, next_step.pattern, seg) do
        {:match, captures, raw, stripped} ->
          frame = build_frame(step_index + 1, captures, raw, stripped, next_step)
          new_ctx = Eclipse.MatchContext.add_frame(ctx, frame, multimatch_keys(next_step))

          handle_step_advance(
            cursor_key,
            next_step,
            step_index + 1,
            new_ctx,
            chain,
            acc_seg,
            conn_pid,
            cursor_table,
            old_idle_slot,
            idle_timeout_ms
          )

        :nomatch ->
          # Neither the repeating step nor the next step matches — hold cursor
          # at the repeating step.
          acc_seg
      end
    end
  end

  def advance_then_maybe(
        cursor_key,
        step_index,
        ctx,
        chain,
        step,
        next_step,
        seg,
        acc_seg,
        conn_pid,
        cursor_table,
        old_idle_slot,
        idle_timeout_ms
      ) do
    case match_chain_step(step.source, step.pattern, seg) do
      {:match, captures, raw, stripped} ->
        # Case 1: maybe matches — advance by 1 (or stay for repeating).
        frame = build_frame(step_index, captures, raw, stripped, step)
        new_ctx = Eclipse.MatchContext.add_frame(ctx, frame, multimatch_keys(step))

        handle_step_advance(
          cursor_key,
          step,
          step_index,
          new_ctx,
          chain,
          acc_seg,
          conn_pid,
          cursor_table,
          old_idle_slot,
          idle_timeout_ms
        )

      :nomatch when not is_nil(next_step) ->
        # Try Case 2: maybe doesn't match — does next step match THIS segment?
        case match_chain_step(next_step.source, next_step.pattern, seg) do
          {:match, captures, raw, stripped} ->
            # Skip the maybe (no frame), apply the next step.
            frame = build_frame(step_index + 1, captures, raw, stripped, next_step)
            new_ctx = Eclipse.MatchContext.add_frame(ctx, frame, multimatch_keys(next_step))
            new_step_index = step_index + 2

            if new_step_index > chain.step_count do
              # WR-05: pass acc_seg so the terminator-step effect composes
              # with bucket-walk mutations rather than discarding them.
              complete_chain(cursor_key, chain, new_ctx, acc_seg, conn_pid, cursor_table)
            else
              # Phase 6.1 D-04 — step_index transition is step_index →
              # new_step_index; old_idle_slot / idle_timeout_ms thread the
              # idle re-arm into update_cursor (cancels the previous slot
              # and arms a fresh timer when idle_timeout_ms is non-nil).
              update_cursor(
                cursor_key,
                new_step_index,
                new_ctx,
                step_index,
                old_idle_slot,
                idle_timeout_ms,
                cursor_table
              )

              acc_seg
            end

          :nomatch ->
            # Case 3: hold cursor unchanged.
            acc_seg
        end

      :nomatch ->
        # Case 3: terminator-position maybe with no next step. Hold.
        acc_seg
    end
  end

  def handle_step_advance(
        cursor_key,
        step,
        step_index,
        new_ctx,
        chain,
        acc_seg,
        conn_pid,
        cursor_table,
        old_idle_slot,
        idle_timeout_ms
      ) do
    cond do
      Map.get(step.modifiers, :repeating) == true ->
        # Repeating — keep cursor at the same step, frame already appended.
        # Phase 6.1 D-04 — step index unchanged on a repeating-step match;
        # idle args flow through inert in Plan 03.
        update_cursor(
          cursor_key,
          step_index,
          new_ctx,
          step_index,
          old_idle_slot,
          idle_timeout_ms,
          cursor_table
        )

        acc_seg

      step_index == chain.step_count ->
        # Terminator reached — completion. WR-05: pass acc_seg so the
        # chain effect composes with prior bucket-walk mutations.
        complete_chain(cursor_key, chain, new_ctx, acc_seg, conn_pid, cursor_table)

      true ->
        # Normal advance to next step.
        # Phase 6.1 D-04 — old_step_index is the index of the step we just
        # matched; new step_index is step_index + 1. Idle args flow through.
        update_cursor(
          cursor_key,
          step_index + 1,
          new_ctx,
          step_index,
          old_idle_slot,
          idle_timeout_ms,
          cursor_table
        )

        acc_seg
    end
  end

  def build_frame(step_index, captures, raw, stripped, step) do
    %Eclipse.MatchContext.Frame{
      step_index: step_index,
      # Thread step_name from the runtime step map onto the
      # Frame. MatchContext.add_frame/3 reads this to choose the merged-key
      # under which to write the frame's named-map captures. Cursor ETS row
      # layout `{key, step_index, ctx, deadline_slot, idle_slot}` (Phase 6.1
      # SPEC Req. 8 / D-03 — slots 4/5 hold {correlation_ref, send_after_ref}
      # | nil after Plan 05; nil in Plan 03) — step_name lives on the frames
      # inside `ctx`, not on the cursor row itself.
      step: Map.get(step, :step_name),
      captures: captures,
      raw_text: raw,
      stripped_text: stripped,
      context: Map.get(step.modifiers, :context)
    }
  end

  def multimatch_keys(step) do
    Map.get(step.modifiers, :multimatch, [])
  end

  # HI-02 — chain skeletons live in the chain-skeletons ETS table,
  # written exclusively by the dispatcher's serialized handle_call /
  # handle_info paths (register / unregister / owner-DOWN). The hot-path
  # cursor-walk read is a lock-free `:ets.lookup/2` — no GenServer hop
  # (D-07). WR-04 — table name passed as arg so the canonical
  # `@chain_skeletons_table` attribute lives in exactly one module
  # (Eclipse.Middleware.TriggerDispatcher). Returns the `%Eclipse.Chain{}`
  # skeleton or `nil`.
  def lookup_skeleton(key, chain_skeletons_table) do
    case :ets.lookup(chain_skeletons_table, key) do
      [{^key, chain}] -> chain
      [] -> nil
    end
  end

  # Phase 6.1 D-04 — Plan 05 active idle re-arm.
  #
  # Slot 5 holds `{corr_ref, sa_ref} | nil`. Re-arm is gated on
  # `new_step_index > old_step_index` (a REAL advance — repeating-step holds
  # and `:nomatch`-via-handoff paths that re-enter at the same step MUST NOT
  # re-arm idle per SPEC Req. 7 / Pitfall 2). When the cursor genuinely
  # advances and `idle_timeout_ms` is non-nil, cancel the old `sa_ref` (best-
  # effort per `Process.cancel_timer/1`) and arm a fresh idle timer (which
  # generates a NEW `corr_ref` via `make_ref/0`, dropping the old correlation
  # token — any in-flight stale timer message for the old `corr_ref` will
  # later observe a slot-corr mismatch in the dispatcher's `:cursor_timeout`
  # handler and drop silently per Req. 11).
  def update_cursor(
        cursor_key,
        new_step_index,
        new_ctx,
        old_step_index,
        old_idle_slot,
        idle_timeout_ms,
        cursor_table
      ) do
    new_idle_slot =
      if new_step_index > old_step_index and idle_timeout_ms != nil and
           idle_timeout_ms != :infinity do
        # Real advance — cancel the OLD `sa_ref` (best-effort; if cancel
        # loses the race, the in-flight message is dropped later by the
        # dispatcher's Req. 11 slot-corr check) and arm a fresh idle
        # timer. The old `corr_ref` is implicitly discarded; the fresh
        # arm generates a new one.
        case old_idle_slot do
          {_old_corr_ref, sa_ref} when is_reference(sa_ref) ->
            Process.cancel_timer(sa_ref)

          nil ->
            :ok
        end

        arm_idle_if_set(idle_timeout_ms, cursor_key)
      else
        # Repeating-step hold OR no idle armed — preserve slot as-is.
        old_idle_slot
      end

    # Phase 6.1 review amendment cosmetic / OpenCode LOW — the three-element
    # update list is applied atomically per `:ets.update_element/3` docs.
    # All three slot writes (step_index, ctx, idle_slot) commit as a single
    # ETS operation; no observer can see slot 2 updated without also seeing
    # slot 5 updated. This guarantee is LOAD-BEARING for the Req. 11 race
    # contract: the timer handler's slot-corr check reads slot 5 in a single
    # `:ets.lookup/2`, so a torn write (advance committed but new `corr_ref`
    # not yet visible) is impossible. DO NOT split into two
    # `:ets.update_element/3` calls (atomicity guarantee per :ets docs).
    case :ets.update_element(cursor_table, cursor_key, [
           {2, new_step_index},
           {3, new_ctx},
           {5, new_idle_slot}
         ]) do
      true ->
        :ok

      # Cursor concurrently deleted (e.g., by :DOWN) — drop quietly per
      # Pitfall 8. The fresh idle timer we just armed above (if any) will
      # fire against a now-deleted row; its message hits the dispatcher's
      # `:cursor_timeout` handler, which drops on the `[]` lookup arm.
      false ->
        :ok
    end
  end

  # Phase 6.1 SPEC Req. 6 — absolute (deadline) timer arm helper. Returns
  # `nil` for `nil` / `:infinity` (no timer armed); for a positive integer
  # ms value, generates a `corr_ref` via `make_ref/0`, schedules an
  # `{:cursor_timeout, key, corr_ref, :absolute_timeout}` message to the
  # dispatcher in `ms` ms, and returns the `{corr_ref, sa_ref}` slot tuple.
  #
  # The `:infinity` clause is defense-in-depth — Plan 02's compile-time
  # normalization writes `nil` to the skeleton for both absent and
  # `:infinity` declarations, so this helper should never see `:infinity` in
  # practice. The clause is retained so a future codepath that bypasses the
  # normalizer cannot smuggle an `:infinity` into `Process.send_after/3`.
  defp arm_deadline_if_set(nil, _key), do: nil
  defp arm_deadline_if_set(:infinity, _key), do: nil

  defp arm_deadline_if_set(ms, key) when is_integer(ms) and ms > 0 do
    arm_timer(key, ms, :absolute_timeout)
  end

  # Phase 6.1 SPEC Req. 7 — idle (re-armable) timer arm helper. Same shape
  # as `arm_deadline_if_set/2` with `:idle_timeout` as the message reason.
  defp arm_idle_if_set(nil, _key), do: nil
  defp arm_idle_if_set(:infinity, _key), do: nil

  defp arm_idle_if_set(ms, key) when is_integer(ms) and ms > 0 do
    arm_timer(key, ms, :idle_timeout)
  end

  # Shared arm implementation. Generates the `corr_ref` correlation token
  # FIRST (via `make_ref/0`) so it can be embedded in the message body, then
  # calls `Process.send_after/3` to obtain the cancellation handle
  # (`sa_ref`). Both refs go into the returned 2-tuple — the `corr_ref` half
  # is compared against the message's embedded ref in the dispatcher's
  # `:cursor_timeout` handler (Req. 11 race contract); the `sa_ref` half is
  # used by `Process.cancel_timer/1` in delete paths.
  #
  # Naming convention locked (review amendment cosmetic / Gemini LOW +
  # OpenCode LOW): `corr_ref` and `sa_ref` so trace/log/source output
  # disambiguates the two refs at a glance.
  #
  # Phase 6.1 Gap Closure 2026-05-11 — IN-04 ghost-timer-on-restart documentation
  # (Decision G-04). `Process.send_after/3` is called
  # with the registered name `Eclipse.Middleware.TriggerDispatcher`
  # (atom destination), not a pid. Per Erlang docs: timer messages
  # to a registered name are silently dropped at delivery time if
  # the name is not registered. This is the DESIRED behavior for
  # ghost timers on dispatcher restart:
  #
  #   1. The old dispatcher arms a timer; cursor row carries the
  #      `{corr_ref, sa_ref}` pair in slot 4/5.
  #
  #   2. The dispatcher GenServer restarts (supervisor crash recovery
  #      or hot upgrade). Per HI-02 / chain_runner.ex module-level
  #      notes, chain skeletons + cursors are in ETS and survive
  #      the restart; the dispatcher's pid is fresh.
  #
  #   3. The old timer fires after restart. Its message is delivered
  #      to whatever process is currently registered under
  #      `Eclipse.Middleware.TriggerDispatcher` (the new dispatcher,
  #      assuming the supervisor brought it back). The new
  #      dispatcher's `handle_info({:cursor_timeout, key, corr_ref,
  #      reason}, state)` runs, but the cursor's slot-corr_ref does
  #      not match the message's corr_ref (different make_ref/0
  #      values across instances; OR the cursor was cleared on
  #      restart) — the message is dropped on the slot-corr mismatch
  #      arm.
  #
  # Future contributors: do NOT switch the destination to a pid to
  # "fix" the timer cancellation. The atom-destination + slot-corr
  # check is the deliberate design for restart resilience.
  defp arm_timer(key, ms, reason) do
    corr_ref = make_ref()

    sa_ref =
      Process.send_after(
        Eclipse.Middleware.TriggerDispatcher,
        {:cursor_timeout, key, corr_ref, reason},
        ms
      )

    {corr_ref, sa_ref}
  end

  # WR-05: `acc_seg` here is the bucket-walk-accumulated segment (mutations
  # from earlier triggers in the same process/2 call already applied) so that
  # the chain's effect composes correctly. The previous code threaded the
  # ORIGINAL `seg` through, which meant a `{:replace, fn}` chain terminator
  # would discard mutations from earlier triggers in the same segment.
  def complete_chain(cursor_key, chain, ctx, acc_seg, conn_pid, cursor_table) do
    {out_seg, notify?} = apply_chain_effect_with_notify_flag(chain, ctx, acc_seg)
    if notify?, do: notify_chain(chain, ctx, out_seg, conn_pid)
    delete_cursor(cursor_key, cursor_table)
    out_seg
  end

  @doc """
  Cancel any armed timers on slots 4/5 (via `Process.cancel_timer/1`) and
  delete the cursor row. SINGLE-PATH delete contract for SPEC Req. 8 — every
  delete site (natural completion, cancel_on, timer firing, conn `:DOWN`,
  owner `:DOWN`, unregister sweep, AND `reset_cursors_on_prompt/5` prompt-
  flush sweep) MUST funnel through here so timer-ref cancellation is
  centralized and the `:deleted | :already_deleted` discriminator is
  observable.

  Returns:

    * `:deleted` — the row existed at entry and was deleted by this call.
    * `:already_deleted` — `:ets.lookup/2` returned `[]` at entry (e.g.,
      a concurrent `:DOWN` sweep or `cancel_on` cursor walk already removed
      it). Callers can use this discriminator to skip side effects (such
      as `notify_chain_cancelled/2`) that would otherwise duplicate.

  The return discriminator is load-bearing for Plan 05's
  `handle_info({:cursor_timeout, ...}, state)` clause, which must NOT emit
  `{:chain_cancelled, ...}` on the `:already_deleted` branch — the conn-
  process `cancel_on` path or natural completion has already notified, and
  the SPEC Req. 9 contract requires a single notification per cursor
  lifecycle event.

  TUPLE-AWARE FROM DAY ONE — slots 4/5 hold `{correlation_ref,
  send_after_ref} | nil`. Plan 03 slots are always `nil`, so the cancel
  pre-pass is inert here; Plan 05 makes it load-bearing without re-editing
  this helper. The `is_reference(sa_ref)` guard is defensive (catches
  malformed slot writes); in practice the slot is always either `nil` or
  `{ref, ref}`.

  Gap Closure 2026-05-11 — slot 6 holds `chain.notify | nil` captured at
  insert; not consumed by this helper (the BL-02 race fix is enforced by
  the dispatcher's :cursor_timeout handler reading slot 6 directly).
  """
  def delete_cursor({_conn_pid, _owner, _chain_id} = key, cursor_table) do
    case :ets.lookup(cursor_table, key) do
      [{^key, _step_idx, _ctx, deadline_slot, idle_slot, _notify_pid}] ->
        _ =
          case deadline_slot do
            {_corr, sa_ref} when is_reference(sa_ref) -> Process.cancel_timer(sa_ref)
            nil -> :ok
          end

        _ =
          case idle_slot do
            {_corr, sa_ref} when is_reference(sa_ref) -> Process.cancel_timer(sa_ref)
            nil -> :ok
          end

        :ets.delete(cursor_table, key)
        GenServer.cast(Eclipse.Middleware.TriggerDispatcher, {:cursor_deleted, key})
        :deleted

      [] ->
        # Row already deleted (e.g., concurrent :DOWN, cancel_on, or
        # natural completion). Return :already_deleted so race-aware
        # callers can skip duplicate notifications (review amendment 1 /
        # OpenCode MEDIUM — enforces SPEC Req. 9 single-notification
        # contract in Plan 05's :cursor_timeout handler).
        :already_deleted
    end
  end

  # LO-04 — defensive fallback. Pre-fix the only clause was the
  # 3-tuple match above; a malformed key (registration mismatch,
  # future refactor that drifts the key shape) would crash the conn
  # process with FunctionClauseError. Log + skip preserves the
  # connection.
  #
  # Phase 6.1 Gap Closure 2026-05-11 — WR-05 (Decision G-04). Returns
  # `:already_deleted` (was `:ok` pre-fix) so all callers can
  # uniformly pattern-match the :deleted | :already_deleted
  # discriminator without a CaseClauseError if a future call site
  # leaks a malformed key through this fallback. The semantic
  # ("no action taken; row is not deleted by this call") aligns
  # cleanly with the existing `:already_deleted` arm of the
  # well-formed clause above. The misleading "backward-compat"
  # phrasing from the prior comment is removed: there is no caller
  # depending on the `:ok` return per REVIEW WR-05 — the change is
  # a strict improvement.
  def delete_cursor(other, _cursor_table) do
    Logger.warning(
      "Eclipse.Middleware.TriggerDispatcher.ChainRunner: malformed cursor key " <>
        "#{inspect(other)} — skipping delete (LO-04)"
    )

    :already_deleted
  end

  @doc """
  Bulk-delete cursor rows matching `match_spec` AFTER cancelling timer refs
  on matched rows. The pre-pass uses `:ets.match/2` to extract slot 4 and 5
  values (`deadline_slot`, `idle_slot`) for each matched row; for each non-nil
  slot the `{correlation_ref, send_after_ref}` tuple is destructured and
  `Process.cancel_timer/1` is called on the `send_after_ref`; then the
  `:ets.match_delete/2` runs.

  Phase 6.1 SPEC Req. 8 / D-03: this is the ONLY supported path for bulk
  cursor deletes (unregister, owner `:DOWN`, conn `:DOWN` sweeps). Direct
  `:ets.match_delete` on the cursor table leaks timer refs (the messages
  still arrive at the dispatcher mailbox and burn cycles until dropped by
  the Req. 11 race contract).

  Slots 4/5 carry `{correlation_ref, send_after_ref} | nil` timer refs
  (deadline + idle), so the cancel pre-pass is load-bearing: any armed
  timer ref is cancelled via `Process.cancel_timer/1` before its row is
  deleted, suppressing the stale-message volume on the dispatcher mailbox.

  The internal `inject_ref_vars/1` helper REQUIRES a 6-tuple match spec
  with literal `:_` atoms in slots 4/5/6 — passing any other shape raises
  `ArgumentError` with a fix-hint naming the contract (Phase 6.1 Gap
  Closure 2026-05-11 / WR-04). The error message points the caller at
  SPEC §Req. 8 amendment for the row shape contract. Prior to Plan 06
  this helper required a 5-tuple and raised `FunctionClauseError`; both
  the arity and the error class changed in lockstep with the BL-02 fix.
  """
  def match_delete_with_timer_cancel(table, match_spec) do
    match_spec_with_refs = inject_ref_vars(match_spec)

    for [d_slot, i_slot, _notify_pid] <- :ets.match(table, match_spec_with_refs) do
      _ =
        case d_slot do
          {_corr, sa_ref} when is_reference(sa_ref) -> Process.cancel_timer(sa_ref)
          _ -> :ok
        end

      _ =
        case i_slot do
          {_corr, sa_ref} when is_reference(sa_ref) -> Process.cancel_timer(sa_ref)
          _ -> :ok
        end
    end

    :ets.match_delete(table, match_spec)
  end

  # Review amendment 6 / OpenCode LOW — pattern-match the literal `:_`
  # atom on slots 4/5/6 so shape mismatches surface as a clear error at
  # this call site rather than silently producing a misformed ETS match
  # spec downstream. The three production call sites in
  # `trigger_dispatcher.ex` (cursor sweeps in unregister, owner :DOWN,
  # conn :DOWN) all pass the expected 6-tuple shape with `:_` literal
  # atoms on slots 4/5/6.
  #
  # Phase 6.1 Gap Closure 2026-05-11 — WR-04 promoted the implicit
  # FunctionClauseError to an explicit ArgumentError with a fix-hint
  # message naming the 6-tuple contract (slots 4=deadline, 5=idle,
  # 6=notify_pid per Plan 06 / SPEC Req. 8 amended). The fail-fast
  # intent is preserved; the change is purely diagnostic — a developer
  # hitting this error mid-stack-trace now sees exactly what to fix
  # instead of an opaque FunctionClauseError on a private helper.
  defp inject_ref_vars({key, step, ctx, :_, :_, :_}) do
    {key, step, ctx, :"$1", :"$2", :"$3"}
  end

  # Phase 6.1 Gap Closure 2026-05-11 — WR-04 ArgumentError catch-all
  # (Decision G-04). Pre-fix, a shape mismatch raised
  # FunctionClauseError with no developer-actionable context. The
  # explicit ArgumentError below names the contract so a developer
  # hitting this error mid-stack-trace immediately sees what to fix.
  defp inject_ref_vars(other) do
    raise ArgumentError,
          "ChainRunner.match_delete_with_timer_cancel/2 requires a 6-tuple match spec " <>
            "with literal :_ atoms in slots 4 (deadline), 5 (idle), and 6 (notify_pid) " <>
            "per Phase 6.1 Gap Closure Amendment 2026-05-11; got #{inspect(other)}. " <>
            "See SPEC §Req. 8 amendment for the row shape contract."
  end

  # Returns {new_seg, notify?}. For :conditional chains the resolver runs
  # synchronously (mirrors apply_effect/3 for triggers) AND the WR-04
  # suppression rule applies — no async {:trigger_match, ...} notify is sent
  # because the synchronous GenServer.call IS the notification.
  def apply_chain_effect_with_notify_flag(%Eclipse.Chain{effect: :conditional} = chain, ctx, seg) do
    out_seg = apply_chain_effect_conditional(chain, ctx, seg)
    {out_seg, false}
  end

  # Phase 6.2 (D-15): One-shot revert for length-1 chains (skeleton path).
  # Reachable from:
  #   (a) Eclipse.Triggers.register_chain/1 with
  #       %Eclipse.Chain{step_count: 1, effect: :gag_once | {:replace_once, _}};
  #   (b) Eclipse.Triggers.gag_once/1 or replace_once/2 called on an
  #       oc_match-declared length-1 chain (the marker-arming branch in
  #       TriggerDispatcher handle_call({:arm_one_shot, ...})).
  # NOT reachable from the oc_match macro flag/spec-opt surface — Req 10 blocks
  # at compile time.
  #
  # Strategy: apply the base effect via apply_chain_effect/3, then look up the
  # live chain-marker from the bucket (D-18: original_effect stash lives on the
  # marker MAP, not the skeleton) to revert via the generalized revert_one_shot/1.
  # This adds one ETS lookup per one-shot match on length-1 chains — acceptable
  # since one-shots are rare (Req 7 design note).
  def apply_chain_effect_with_notify_flag(
        %Eclipse.Chain{effect: :gag_once, owner: owner, id: id, direction: dir} = chain,
        ctx,
        seg
      ) do
    out_seg = apply_chain_effect(:gag, ctx, seg)
    # Look up the bucket-walk marker to get original_effect for revert (D-18).
    # The skeleton's effect stays :gag_once until the next register/update cycle.
    # One ETS lookup per one-shot match — acceptable cost (one-shots are rare).
    # WR-05 fix: Map.fetch! (was Map.get(_, :line) default). Every step map
    # produced by insert_chain_row/3 and the macro pipeline has :source. A
    # silent default could misroute the lookup to the wrong bucket; a
    # KeyError is more diagnosable.
    step_source = chain.steps |> hd() |> Map.fetch!(:source)
    {:ok, table} = TriggerDispatcher.table_for_direction_source(dir, step_source)

    case :ets.lookup(table, {owner, id}) do
      [{_, marker}] -> TriggerDispatcher.revert_one_shot(marker)
      [] -> :ok
    end

    {out_seg, true}
  end

  def apply_chain_effect_with_notify_flag(
        %Eclipse.Chain{
          effect: {:replace_once, value_or_fun},
          owner: owner,
          id: id,
          direction: dir
        } = chain,
        ctx,
        seg
      ) do
    # CR-01 fix: delegate to {:replace_once, _} (NOT {:replace, _}). The
    # {:replace, fun} clause is guarded by is_function(fun, 2); a literal
    # binary would fall through to the catchall and the replacement text
    # would be silently dropped on the wire. {:replace_once, _} at
    # apply_chain_effect/3 below handles both literal and closure shapes.
    out_seg = apply_chain_effect({:replace_once, value_or_fun}, ctx, seg)
    # WR-05 fix: Map.fetch! (was Map.get(_, :line) default). See sibling
    # clause above — silent bucket-misroute is the wrong failure mode.
    step_source = chain.steps |> hd() |> Map.fetch!(:source)
    {:ok, table} = TriggerDispatcher.table_for_direction_source(dir, step_source)

    case :ets.lookup(table, {owner, id}) do
      [{_, marker}] -> TriggerDispatcher.revert_one_shot(marker)
      [] -> :ok
    end

    {out_seg, true}
  end

  def apply_chain_effect_with_notify_flag(%Eclipse.Chain{effect: effect}, ctx, seg) do
    {apply_chain_effect(effect, ctx, seg), true}
  end

  # Phase 6.1 Gap Closure 2026-05-11 — BL-03 defensive catch-all
  # (Decision G-03). Sibling `apply_chain_effect/3` (chain_runner.ex
  # below) and `apply_effect/3` (trigger_dispatcher.ex apply_effect/3
  # catch-all) both have a catch-all that returns the segment unchanged
  # on a malformed input. Production data paths through
  # `apply_chain_effect_with_notify_flag/3` are policed by
  # `Validation.validate_chain_effect` at register time, so this clause
  # is unreachable in milestone-1 code. It exists to guard against:
  #
  #   - Future refactors that bypass validate_chain_effect.
  #   - Test helpers that construct a chain map instead of a struct.
  #   - Programmatic registration bypass introduced by a later phase.
  #
  # Returns `{seg, false}` so the caller's `if notify?` branch in
  # `complete_chain/6` suppresses the spurious `{:trigger_match, ...}`
  # send for the misconfigured chain. Emits a Logger.warning so
  # operators see the bypass.
  def apply_chain_effect_with_notify_flag(other, _ctx, seg) do
    Logger.warning(
      "Eclipse.Middleware.TriggerDispatcher.ChainRunner: unexpected chain " <>
        "shape #{inspect(other)} in apply_chain_effect_with_notify_flag — " <>
        "segment unchanged, notify suppressed"
    )

    {seg, false}
  end

  # Phase 6.2 D-15 nil-skeleton fallback — applies effect from a chain-marker map
  # directly (no skeleton needed) and reverts one-shot effects via the generalized
  # TriggerDispatcher.revert_one_shot/1. Used by maybe_start_chain/7 when
  # lookup_skeleton/2 returns nil (test-direct-inserted markers, recovery path).
  # Always notifies; the caller sends {:trigger_match, ...} if marker.notify is a pid.
  # Returns the new segment.
  defp apply_chain_effect_from_marker_with_revert(marker, chain_id, ctx, seg) do
    # WR-04 fix: delegate to apply_chain_effect/3 for ALL effect kinds instead
    # of inlining a parallel implementation. The {:replace_once, _} clause on
    # apply_chain_effect/3 already handles both literal-binary and closure
    # shapes (CR-01 fix in apply_chain_effect_with_notify_flag now delegates
    # similarly). Single audit point for effect application semantics —
    # divergence between sibling paths (which caused CR-01) is now structural.
    out_seg = apply_chain_effect(marker.effect, ctx, seg)

    case marker.effect do
      e when e == :gag_once or (is_tuple(e) and elem(e, 0) == :replace_once) ->
        TriggerDispatcher.revert_one_shot(Map.put(marker, :chain_id, chain_id))

      _ ->
        :ok
    end

    out_seg
  end

  def apply_chain_effect(:none, _ctx, seg), do: seg

  def apply_chain_effect(:gag, _ctx, seg) do
    %{seg | flags: MapSet.put(seg.flags, :gag)}
  end

  # Phase 6.2 (D-15): One-shot effect application for apply_chain_effect/3.
  # These clauses are used by the skeleton path (apply_chain_effect_with_notify_flag/3
  # one-shot clauses above) AND directly by apply_chain_effect_from_marker_with_revert/4
  # (nil-skeleton fallback for test-direct-inserted markers). The revert is NOT
  # performed here — it is the caller's responsibility per D-04 single-audit-point.
  def apply_chain_effect(:gag_once, _ctx, seg) do
    %{seg | flags: MapSet.put(seg.flags, :gag)}
  end

  def apply_chain_effect({:replace_once, value_or_fun}, ctx, seg) do
    # Delegate to the :replace handler for functions; handle literal binaries
    # directly since apply_chain_effect({:replace, _}, ...) is guarded by
    # is_function(_, 2) and would fall through to the catchall for literals.
    if is_function(value_or_fun, 2) do
      apply_chain_effect({:replace, value_or_fun}, ctx, seg)
    else
      case value_or_fun do
        new_text when is_binary(new_text) ->
          %{seg | raw_text: new_text, stripped_text: new_text}

        _ ->
          seg
      end
    end
  end

  def apply_chain_effect({:replace, fun}, ctx, seg) when is_function(fun, 2) do
    case fun.(ctx, seg) do
      new_text when is_binary(new_text) ->
        %{seg | raw_text: new_text, stripped_text: new_text}

      other ->
        # IN-06 — mirror the trigger path's non-binary warning so plugin
        # authors see the same debug signal regardless of registration shape.
        Logger.warning(
          "Eclipse.Middleware.TriggerDispatcher: :replace chain closure returned " <>
            "non-binary #{inspect(other)} — segment unchanged"
        )

        seg
    end
  rescue
    # HI-01 — rescue Elixir :error exceptions from user :replace closures so
    # a buggy plugin doesn't crash the connection process.
    e ->
      Logger.warning(
        "Eclipse.Middleware.TriggerDispatcher: :replace chain closure raised " <>
          Exception.message(e) <> " — segment unchanged"
      )

      seg
  catch
    # WR-01 — `rescue` only catches `:error`; `throw` and `exit` from a user
    # closure would still propagate up through process/2 and crash the
    # connection process. Catch both classes here so the rescue's
    # plugin-isolation contract holds for ALL three exception classes.
    kind, value when kind in [:throw, :exit] ->
      Logger.warning(
        "Eclipse.Middleware.TriggerDispatcher: :replace chain closure " <>
          "#{kind} #{inspect(value)} — segment unchanged"
      )

      seg
  end

  def apply_chain_effect(_effect, _ctx, seg), do: seg

  # :conditional chain effect — synchronously resolve via the plugin's
  # handle_call({:resolve_conditional, id, ctx, seg}, ...). On timeout or
  # invalid return shape, fail open (segment unchanged) per D-22. The
  # captures arg is the full %Eclipse.MatchContext{} — uniform with the rest
  # of the Phase 6 handler surface. Resolvers pattern-match on `frames` for
  # positional captures (regex without named groups) or on `merged` for
  # named captures. Conditional resolvers stay arity-3 (no conn_pid
  # threading per WARNING dim 7); only the captures shape is unified here.
  def apply_chain_effect_conditional(%Eclipse.Chain{notify: pid, id: id}, ctx, seg)
      when is_pid(pid) do
    # 50ms — see module-level comment; canonical value lives in
    # TriggerDispatcher.@conditional_timeout (D-21).
    case GenServer.call(
           pid,
           {:resolve_conditional, id, ctx, seg},
           50
         ) do
      {effect, _new_state} when effect in [:none, :gag] ->
        apply_chain_effect(effect, ctx, seg)

      {{:replace, _} = effect, _new_state} ->
        apply_chain_effect(effect, ctx, seg)

      other ->
        Logger.warning(
          "Eclipse.Middleware.TriggerDispatcher: conditional chain resolver returned " <>
            "#{inspect(other)} for #{inspect(id)} on #{inspect(pid)} — fail open"
        )

        seg
    end
  catch
    # WR-02 — split the catch arm so timeout is distinguishable from a
    # resolver crash or `:noproc` (mirrors the trigger-path shape at
    # trigger_dispatcher.ex:924-940).
    :exit, {:timeout, _} ->
      Logger.warning(
        "Eclipse.Middleware.TriggerDispatcher: conditional chain resolver timeout for " <>
          "#{inspect(id)} on #{inspect(pid)} (>50ms) — fail open"
      )

      seg

    :exit, reason ->
      Logger.warning(
        "Eclipse.Middleware.TriggerDispatcher: conditional chain resolver exit " <>
          "#{inspect(reason)} for #{inspect(id)} on #{inspect(pid)} — fail open"
      )

      seg
  end

  def apply_chain_effect_conditional(_chain, _ctx, seg), do: seg

  def notify_chain(%Eclipse.Chain{notify: nil}, _ctx, _seg, _conn_pid), do: :ok

  def notify_chain(%Eclipse.Chain{notify: pid, id: id}, ctx, seg, conn_pid)
      when is_pid(pid) do
    send(pid, {:trigger_match, id, ctx, seg, conn_pid})
    :ok
  end

  @doc """
  Send a `{:chain_cancelled, chain.id, reason}` message to `chain.notify`
  per SPEC Req. 9. No-op for chains with `notify: nil` (imperatively-
  registered chains may omit notify per chain.ex:88-98 — Pitfall 6 nil
  guard).

  Reasons are restricted to the three SPEC-locked atoms: `:cancel_on`,
  `:absolute_timeout`, `:idle_timeout`. Any other reason raises
  `FunctionClauseError` via the guard clause — surfaces logic bugs in
  callers fail-fast rather than silently emitting a malformed message.

  Natural completion (`complete_chain/6`) does NOT call this helper — it
  uses `notify_chain/4` with `{:trigger_match, ...}` instead (different
  message shape; different lifecycle event — Req. 9 boundary).
  """
  def notify_chain_cancelled(%Eclipse.Chain{notify: nil}, _reason), do: :ok

  def notify_chain_cancelled(%Eclipse.Chain{notify: pid, id: id}, reason)
      when is_pid(pid) and reason in [:cancel_on, :absolute_timeout, :idle_timeout] do
    send(pid, {:chain_cancelled, id, reason})
    :ok
  end

  @doc """
  Returns `true` if ANY entry in `chain.cancel_on` matches `seg` per SPEC
  Req. 1 (OR composition of multiple cancel_on lines).

  Reuses `match_chain_step/3` per RESEARCH Pitfall 3 — cancel patterns have
  IDENTICAL matching semantics to step patterns (same `source` + `pattern`
  shape). The captures / raw / stripped values returned by the matcher are
  discarded — cancel patterns don't materialize frames.

  Returns `false` immediately if `chain.cancel_on == []` (the common case —
  most chains have no cancel_on patterns; this is the empty-list shortcut).

  The third arg (`_ctx`) is the cursor's current `%Eclipse.MatchContext{}` —
  accepted for forward-compatibility with future capture-aware cancel
  semantics, but ignored today because the matcher's contract is
  `(source, pattern, seg) -> :match | :nomatch` with no captures-so-far
  input.
  """
  def cancel_match?(%Eclipse.Chain{cancel_on: []}, _seg, _ctx), do: false

  def cancel_match?(%Eclipse.Chain{cancel_on: patterns}, seg, _ctx)
      when is_list(patterns) do
    Enum.any?(patterns, fn %{source: src, pattern: pat} ->
      case match_chain_step(src, pat, seg) do
        {:match, _captures, _raw, _stripped} -> true
        _ -> false
      end
    end)
  end

  # Phase 6.1 Gap Closure 2026-05-11 — WR-02 ordering-invariant documentation
  # (Decision G-04).
  #
  # The body calls `maybe_flush_chain_on_prompt/5` (which sends
  # `{:trigger_match, ...}` to chain.notify via notify_chain/4) and
  # THEN calls `delete_cursor/2` (which cancels armed timer refs and
  # deletes the row). The notify-before-delete ordering is safe
  # because:
  #
  #   1. The conn process's `:ets.delete` inside delete_cursor/2 is
  #      synchronous — the row is gone BEFORE this function returns.
  #
  #   2. The dispatcher GenServer cannot dequeue any in-flight
  #      `{:cursor_timeout, ...}` timer message until the conn process
  #      finishes its current `process/2` call (the conn process is
  #      the message sender, not the receiver — but the timer fires
  #      land in the dispatcher's mailbox, and the dispatcher
  #      serializes its handle_info processing). When the dispatcher
  #      eventually dequeues a racing timer message for this cursor,
  #      :ets.lookup/2 returns `[]` and the handler drops on the `[]`
  #      arm — no duplicate :chain_cancelled.
  #
  # The alternate ordering (delete-first, notify-after) would also be
  # safe, but the current order ships first because notify-before-
  # delete makes the "chain done" signal arrive at the observer
  # while the cursor is still observable in ETS — useful for
  # diagnostic introspection in plugin handlers that snapshot state.
  def reset_cursors_on_prompt(
        conn_pid,
        prompt_seg,
        cursor_table,
        cursor_index_table,
        chain_skeletons_table
      ) do
    # HI-03 — cursor-index is keyed by {conn_pid, owner, chain_id}; match
    # against the conn_pid prefix to enumerate active cursors.
    cursor_pairs =
      :ets.match(cursor_index_table, {{conn_pid, :"$1", :"$2"}})
      |> Enum.map(fn [owner, chain_id] -> {owner, chain_id} end)

    Enum.each(cursor_pairs, fn {owner, chain_id} ->
      chain = lookup_skeleton({owner, chain_id}, chain_skeletons_table)

      if chain && chain.reset_on_prompt do
        key = {conn_pid, owner, chain_id}
        maybe_flush_chain_on_prompt(key, chain, prompt_seg, conn_pid, cursor_table)

        # Phase 6.1 review amendment 1 — prompt-flush sweep routes through
        # unified delete_cursor/2 so armed timer refs (slots 4/5) are
        # cancelled before :ets.delete (closes the Gemini-flagged timer-leak
        # window on prompt-flush of reset_on_prompt: true chains that have
        # armed timeout:/idle_timeout: values).
        #
        # The `_ =` discard on the return value is intentional:
        # `reset_cursors_on_prompt/5` is best-effort sweep semantics;
        # whether the row was :deleted or :already_deleted is not actionable
        # here (no notification dependency on the discriminator at this site —
        # that's Plan 05's :cursor_timeout handler's concern).
        _ = delete_cursor(key, cursor_table)
      end
    end)
  end

  # Prompt-as-flush — if the cursor has accumulated frames and the chain is
  # not :conditional, fire the chain's notify with the prompt segment. The
  # declared chain `effect:` is intentionally NOT applied: that effect belongs
  # to the terminator step that didn't actually match, and the prompt segment
  # is unrelated to the chain's content. Conditional chains skip the fire
  # entirely (no synchronous resolver path on prompt boundaries — D-21/D-22
  # only run on terminator-step match).
  def maybe_flush_chain_on_prompt(_cursor_key, %Eclipse.Chain{effect: :conditional}, _, _, _),
    do: :ok

  def maybe_flush_chain_on_prompt(cursor_key, chain, prompt_seg, conn_pid, cursor_table) do
    # Phase 6.1 SPEC Req. 8 / D-03 — 6-tuple cursor row (Gap Closure
    # 2026-05-11); trailing `_deadline_slot, _idle_slot, _notify_pid` are
    # unused here. Slots 4/5 are `{correlation_ref, send_after_ref} | nil`
    # (Plan 05 timer refs). Slot 6 is the cursor-insert-time cache of
    # `chain.notify` — unused here because prompt-flush emits
    # `:trigger_match` via notify_chain/4, NOT `:chain_cancelled` (the
    # slot-6 cache is consumed only by the dispatcher's :cursor_timeout
    # handler for race-free :chain_cancelled emission).
    case :ets.lookup(cursor_table, cursor_key) do
      [
        {_key, _step_index, %Eclipse.MatchContext{frames: [_ | _]} = ctx, _deadline_slot,
         _idle_slot, _notify_pid}
      ] ->
        notify_chain(chain, ctx, prompt_seg, conn_pid)

      _ ->
        :ok
    end
  end

  # match_chain_step/3 is the chain-step variant of match_trigger/2 — same
  # regex / GMCP-prefix semantics, but returns named-captures + raw/stripped
  # text for MatchContext.Frame construction.
  def match_chain_step(:gmcp, prefix, %Eclipse.Segment{type: :gmcp, header: h})
      when is_binary(h) and is_binary(prefix) do
    if h == prefix or String.starts_with?(h, prefix <> ".") do
      {:match, %{}, h, h}
    else
      :nomatch
    end
  end

  def match_chain_step(src, %Regex{} = re, %Eclipse.Segment{
        type: src,
        raw_text: raw,
        stripped_text: stripped
      })
      when is_binary(stripped) do
    # Try named captures first; if none, fall back to a positional list.
    case Regex.named_captures(re, stripped) do
      nil ->
        :nomatch

      named when map_size(named) > 0 ->
        {:match, atomize_keys(named), raw, stripped}

      _empty ->
        # No named groups — use positional captures (5.2-style list of strings).
        case Regex.run(re, stripped, capture: :all_but_first) do
          nil -> :nomatch
          captures -> {:match, captures, raw, stripped}
        end
    end
  end

  def match_chain_step(_, _, _), do: :nomatch

  # LO-06 — `String.to_atom/1` here is intentional. Atom names come from
  # regex `(?<name>...)` capture-group names, which originate from plugin
  # source (compile-time, bounded set authored by trusted code). A plugin
  # that built regexes from external input — config files, MUD-supplied
  # data — would risk unbounded atom-table growth, but no such code path
  # exists today. Defense-in-depth via `String.to_existing_atom/1` would
  # require plugins to pre-declare every capture-key atom (substantial UX
  # hit for marginal safety benefit per the post-refactor review). Revisit
  # if/when external-regex sources land.
  def atomize_keys(string_map) do
    Enum.into(string_map, %{}, fn {k, v} -> {String.to_atom(k), v} end)
  end
end
