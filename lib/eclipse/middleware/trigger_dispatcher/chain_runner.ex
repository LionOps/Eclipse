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
    case match_chain_step(marker.source, marker.pattern, seg) do
      {:match, captures, raw, stripped} ->
        chain = lookup_skeleton({marker.owner, marker.chain_id}, chain_skeletons_table)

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
            {out_seg, notify?} = apply_chain_effect_with_notify_flag(chain, ctx, acc)
            if notify?, do: notify_chain(chain, ctx, out_seg, conn_pid)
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
            key = {conn_pid, marker.owner, marker.chain_id}

            if :ets.insert_new(cursor_table, {key, 2, ctx}) do
              :ets.insert(cursor_index_table, {key})

              GenServer.cast(
                Eclipse.Middleware.TriggerDispatcher,
                {:cursor_started, marker, conn_pid, ctx}
              )
            end

            acc
          end
        else
          acc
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
  def advance_cursor(cursor_key, step_index, ctx, chain, seg, acc_seg, conn_pid, cursor_table) do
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
        cursor_table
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
        cursor_table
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
        cursor_table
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
          cursor_table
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
            cursor_table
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
        cursor_table
      ) do
    # Note: advance_cursor/7 only computes `next_step` for the :then_maybe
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
            cursor_table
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
        cursor_table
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
          cursor_table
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
              update_cursor(cursor_key, new_step_index, new_ctx, cursor_table)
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
        cursor_table
      ) do
    cond do
      Map.get(step.modifiers, :repeating) == true ->
        # Repeating — keep cursor at the same step, frame already appended.
        update_cursor(cursor_key, step_index, new_ctx, cursor_table)
        acc_seg

      step_index == chain.step_count ->
        # Terminator reached — completion. WR-05: pass acc_seg so the
        # chain effect composes with prior bucket-walk mutations.
        complete_chain(cursor_key, chain, new_ctx, acc_seg, conn_pid, cursor_table)

      true ->
        # Normal advance to next step.
        update_cursor(cursor_key, step_index + 1, new_ctx, cursor_table)
        acc_seg
    end
  end

  def build_frame(step_index, captures, raw, stripped, step) do
    %Eclipse.MatchContext.Frame{
      step_index: step_index,
      # Thread step_name from the runtime step map onto the
      # Frame. MatchContext.add_frame/3 reads this to choose the merged-key
      # under which to write the frame's named-map captures. Cursor ETS row
      # layout `{key, step_index, ctx}` is unchanged — step_name lives on
      # the frames inside `ctx`, not on the cursor row itself.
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

  def update_cursor(cursor_key, new_step_index, new_ctx, cursor_table) do
    case :ets.update_element(cursor_table, cursor_key, [{2, new_step_index}, {3, new_ctx}]) do
      true -> :ok
      # Cursor concurrently deleted (e.g., by :DOWN) — drop quietly per Pitfall 8.
      false -> :ok
    end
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

  def delete_cursor({_conn_pid, _owner, _chain_id} = key, cursor_table) do
    :ets.delete(cursor_table, key)
    GenServer.cast(Eclipse.Middleware.TriggerDispatcher, {:cursor_deleted, key})
  end

  # LO-04 — defensive fallback. Pre-fix the only clause was the 3-tuple
  # match above; a malformed key (registration mismatch, future
  # refactor that drifts the key shape) would crash the conn process
  # with FunctionClauseError. Log + skip preserves the connection.
  def delete_cursor(other, _cursor_table) do
    Logger.warning(
      "Eclipse.Middleware.TriggerDispatcher.ChainRunner: malformed cursor key " <>
        "#{inspect(other)} — skipping delete (LO-04)"
    )

    :ok
  end

  # Returns {new_seg, notify?}. For :conditional chains the resolver runs
  # synchronously (mirrors apply_effect/3 for triggers) AND the WR-04
  # suppression rule applies — no async {:trigger_match, ...} notify is sent
  # because the synchronous GenServer.call IS the notification.
  def apply_chain_effect_with_notify_flag(%Eclipse.Chain{effect: :conditional} = chain, ctx, seg) do
    out_seg = apply_chain_effect_conditional(chain, ctx, seg)
    {out_seg, false}
  end

  def apply_chain_effect_with_notify_flag(%Eclipse.Chain{effect: effect}, ctx, seg) do
    {apply_chain_effect(effect, ctx, seg), true}
  end

  def apply_chain_effect(:none, _ctx, seg), do: seg

  def apply_chain_effect(:gag, _ctx, seg) do
    %{seg | flags: MapSet.put(seg.flags, :gag)}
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
        :ets.delete(cursor_table, key)
        GenServer.cast(Eclipse.Middleware.TriggerDispatcher, {:cursor_deleted, key})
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
    case :ets.lookup(cursor_table, cursor_key) do
      [{_key, _step_index, %Eclipse.MatchContext{frames: [_ | _]} = ctx}] ->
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
