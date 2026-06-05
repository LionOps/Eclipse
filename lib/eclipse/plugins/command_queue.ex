defmodule Eclipse.Plugins.CommandQueue do
  @moduledoc """
  Pluggable command queue for game automation (CMB-01, CMB-02).

  `Eclipse.Plugins.CommandQueue` is the controlled send path between the
  combat behavior tree engine and the MUD server socket. It manages 14
  Aetolia-specific queue types, each with its own FSM state (`:ready`,
  `:sending`, `:waiting`) and an Erlang `:queue`-backed entry list.

  ## Design: 14-type config map

  All queue types are defined at compile time as the `@all_types` map. Keys
  are atoms sourced from `Map.keys(@all_types)` — never from GMCP or user
  input (atom-table security invariant from CLAUDE.md). The map value is the
  prefix string sent to the server before the command payload (nil means no
  prefix for `immediate` and `free` types).

  ## Prompt-driven fire model

  On each `:eclipse_prompt` event, `process_all_ready/2` iterates all 14
  queue types. For each queue where `fsm == :ready` and entries are non-empty,
  the head entry is dequeued, sentinel-wrapped, and injected as a `:client`-
  source `:line` segment via `ConnectionHandler.inject/2`. The queue FSM
  transitions to `:sending`.

  ## Sentinel-wrap formula

  Each fired command is wrapped with sentinel echo markers so the queue can
  observe when the MUD begins executing it (sentinel-start) and when each
  command in the entry completes (sentinel-tag). Imperative triggers registered
  in `eclipse_init/1` gag these echoes from client display and drive FSM
  transitions via `handle_info({:trigger_match, ...})`.

  ## `free` queue type

  The `free` type reads balance-state ETS at fire time and picks `"queue eq"`
  or `"queue bal"` based on which balance recovers sooner. Falls back to
  `"queue eqbal"` when the ETS table is unavailable (balance plugin not running).

  ## `axes` queue type

  The `axes` type uses `"queue axes2"` when `opts[:both] == true`, otherwise
  `"queue axes"`.

  ## `immediate` queue type

  The `immediate` type fires commands directly without any `queue` prefix —
  commands are sent as-is with sentinel wrapping only.

  ## No ETS

  All queue state lives in the GenServer's state map — no ETS tables are
  created or read by this plugin. This is intentional: the queue FSM is
  per-process, not shared.

  ## Sentinel gag + notify

  Each sentinel trigger uses `effect: :gag, notify: self()` — a single
  trigger both suppresses the echo from client display (gag) and delivers
  the match envelope to this process (notify). This is confirmed valid by
  reading `trigger_dispatcher.ex` `apply_trigger/4` — notify fires for every
  non-conditional effect.
  """

  use Eclipse.Plugin, name: :eclipse_command_queue, deps: []

  alias Eclipse.{ConnectionHandler, Events, Segment, Trigger, Triggers}

  # ---------------------------------------------------------------------------
  # Per-type queue state
  # ---------------------------------------------------------------------------

  defmodule QueueState do
    @moduledoc """
    Per-type queue FSM state.

    Fields:
    - `type`        — the queue type atom (e.g. `:eqbal`)
    - `prefix`      — prefix string for the `queue <type>` command, or nil
    - `fsm`         — `:ready | :sending | :waiting`
    - `entries`     — Erlang `:queue` of entry maps
    - `current_uid` — uid of the in-flight entry (nil when fsm == :ready)
    - `uid_table`   — %{uid => entry_map} for sentinel reverse-lookup
    """
    defstruct [:type, :prefix, :fsm, :entries, :current_uid, :uid_table]
  end

  # ---------------------------------------------------------------------------
  # Closed compile-time type config map
  #
  # Queue type atoms come ONLY from Map.keys(@all_types). They are NEVER built
  # from GMCP, user input, or any runtime-constructed string — this is a hard
  # security invariant (CLAUDE.md atom-table safety).
  # ---------------------------------------------------------------------------
  @all_types %{
    eqbal: "queue eqbal",
    bal: "queue bal",
    eq: "queue eq",
    tree: "queue tree",
    focus: "queue focus",
    pill: "queue pill",
    pipe: "queue pipe",
    poultice: "queue poultice",
    elixir: "queue elixir",
    anabiotic: "queue anabiotic",
    ability: "queue ability",
    # immediate — commands sent directly, no prefix
    immediate: nil,
    # axes — uses "queue axes2" variant when opts.both == true
    axes: "queue axes",
    # free — picks bal|eq at send time from balance-state ETS;
    #        falls back to "queue eqbal" when ETS is unavailable
    free: nil
  }

  # Balance-state ETS table name owned by the balance plugin. This is a
  # compile-time placeholder. The rescue in resolve_prefix/3 makes the exact
  # name non-load-bearing until the balance plugin ships.
  @phase9_balance_table :phase9_balance_state

  # ---------------------------------------------------------------------------
  # eclipse_init/1 — override to build queue state and register sentinel triggers
  # ---------------------------------------------------------------------------

  @impl Eclipse.Plugin
  def eclipse_init(_opts) do
    queues =
      Map.new(@all_types, fn {qtype, prefix} ->
        {qtype,
         %QueueState{
           type: qtype,
           prefix: prefix,
           fsm: :ready,
           entries: :queue.new(),
           current_uid: nil,
           uid_table: %{}
         }}
      end)

    # Register sentinel triggers imperatively. MUST be called from eclipse_init/1
    # (not start_link/init) so triggers re-register after TriggerDispatcher restart.
    # CLAUDE.md invariant: imperative triggers are lost on dispatcher restart.
    register_sentinel_triggers()

    {:ok,
     %{
       queues: queues,
       conn_pid: nil,
       sep: " && ",
       # Per-type amnesia toggle: touch amnesia is prepended by default for
       # eqbal only (the primary balance queue in Aetolia). Other types do
       # not need it. Map value true = include touch amnesia in sentinel wrap.
       amnesia: %{eqbal: true}
     }}
  end

  # ---------------------------------------------------------------------------
  # Public API — GenServer cast wrappers
  #
  # These functions are the entry points for the combat BT engine.
  # They cast messages to the registered plugin process (name: :eclipse_command_queue).
  # ---------------------------------------------------------------------------

  @doc """
  Append a command group to the rear of the named queue.

  `qtype` must be one of the 14 keys in `@all_types`. `commands` is a list
  of command strings (pre-grouped per entry). `opts` may include `both: true`
  for the axes queue.
  """
  @spec append(atom(), [binary()], keyword()) :: :ok
  def append(qtype, commands, opts \\ []) when is_atom(qtype) and is_list(commands) do
    GenServer.cast(__MODULE__, {:append, qtype, commands, opts})
  end

  @doc """
  Prepend a command group to the front of the named queue (high-priority send).

  Same semantics as `append/3` but uses `:queue.in_r/2` so the entry is the
  next one dequeued on the following prompt.
  """
  @spec budge(atom(), [binary()], keyword()) :: :ok
  def budge(qtype, commands, opts \\ []) when is_atom(qtype) and is_list(commands) do
    GenServer.cast(__MODULE__, {:budge, qtype, commands, opts})
  end

  @doc """
  Clear all entries from the named queue and reset its FSM to `:ready`.

  Also resets `current_uid` and `uid_table` — the in-flight entry (if any)
  is abandoned. Any sentinel echoes from the abandoned entry are silently
  ignored by the sentinel FSM handlers (stale uid not in uid_table).
  Pending entries that have not yet fired are also discarded.
  """
  @spec clear(atom()) :: :ok
  def clear(qtype) when is_atom(qtype) do
    GenServer.cast(__MODULE__, {:clear, qtype})
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks — cast handlers
  # ---------------------------------------------------------------------------

  # Compile-time set of valid queue type atoms. Used to validate qtype in
  # handle_cast handlers — unknown qtypes log a warning and no-op rather than
  # crashing with a MatchError on nil (since state.queues[unknown] == nil).
  @valid_qtypes MapSet.new(Map.keys(@all_types))

  @impl GenServer
  def handle_cast({:append, qtype, commands, opts}, state) do
    if MapSet.member?(@valid_qtypes, qtype) do
      entry = %{uid: gen_uid(), commands: commands, opts: opts, tags: MapSet.new()}
      %QueueState{} = qs = state.queues[qtype]
      new_qs = %QueueState{qs | entries: :queue.in(entry, qs.entries)}
      {:noreply, %{state | queues: Map.put(state.queues, qtype, new_qs)}}
    else
      Logger.warning("CommandQueue.append: unknown qtype #{inspect(qtype)} — ignored")
      {:noreply, state}
    end
  end

  def handle_cast({:budge, qtype, commands, opts}, state) do
    if MapSet.member?(@valid_qtypes, qtype) do
      entry = %{uid: gen_uid(), commands: commands, opts: opts, tags: MapSet.new()}
      %QueueState{} = qs = state.queues[qtype]
      new_qs = %QueueState{qs | entries: :queue.in_r(entry, qs.entries)}
      {:noreply, %{state | queues: Map.put(state.queues, qtype, new_qs)}}
    else
      Logger.warning("CommandQueue.budge: unknown qtype #{inspect(qtype)} — ignored")
      {:noreply, state}
    end
  end

  def handle_cast({:clear, qtype}, state) do
    if MapSet.member?(@valid_qtypes, qtype) do
      %QueueState{} = qs = state.queues[qtype]

      cleared_qs = %QueueState{
        qs
        | fsm: :ready,
          entries: :queue.new(),
          current_uid: nil,
          uid_table: %{}
      }

      {:noreply, %{state | queues: Map.put(state.queues, qtype, cleared_qs)}}
    else
      Logger.warning("CommandQueue.clear: unknown qtype #{inspect(qtype)} — ignored")
      {:noreply, state}
    end
  end

  # ---------------------------------------------------------------------------
  # Sentinel trigger handle_info clauses
  #
  # Author-defined handle_info clauses match AHEAD of macro-injected defaults
  # (Eclipse.Plugin invariant). Imperative trigger ids have no auto-injected
  # handle_info clause, so these are the only handlers for sentinel ids.
  #
  # Captures for imperative triggers are a plain list from Regex.run/3 with
  # capture: :all_but_first (trigger_dispatcher.ex match_trigger/2). Named
  # groups in the pattern produce a list in declaration order.
  #   sentinel_start pattern: ^<q-{qtype}-(?<uid>[a-z0-9]+)>$ => [uid]
  #   sentinel_tag pattern:   ^<q-{qtype}-(?<uid>[a-z0-9]+)-(?<index>\d+)>$ => [uid, index]
  # ---------------------------------------------------------------------------

  # Sentinel-start echo: drive SENDING -> WAITING FSM transition.
  # The trigger id is :"sentinel_start_{qtype}" — extract qtype by stripping the
  # prefix string from the atom's string representation.
  # String.to_existing_atom/1 is safe: the qtype atom was created at
  # register_sentinel_triggers/0 time from the compile-time @all_types map.
  @impl GenServer
  def handle_info(
        {:trigger_match, id, [uid], _seg, _conn_pid},
        state
      )
      when is_atom(id) do
    id_str = Atom.to_string(id)

    cond do
      String.starts_with?(id_str, "sentinel_start_") ->
        qtype =
          id_str |> String.replace_prefix("sentinel_start_", "") |> String.to_existing_atom()

        new_state = on_sentinel_start(state, qtype, uid)
        {:noreply, new_state}

      String.starts_with?(id_str, "sentinel_tag_") ->
        # Single-element captures list — shouldn't happen for sentinel_tag (needs uid + index),
        # but guard against stale or malformed messages.
        {:noreply, state}

      true ->
        # Non-sentinel single-capture trigger — not used by CommandQueue.
        # If future imperative triggers with 1-element captures are added here,
        # delegation to the appropriate handler must be implemented explicitly.
        {:noreply, state}
    end
  end

  # Sentinel-tag echo: drive WAITING -> READY + PubSub completion event.
  # Two-element captures list: [uid, index_str].
  def handle_info(
        {:trigger_match, id, [uid, index_str], _seg, _conn_pid},
        state
      )
      when is_atom(id) do
    id_str = Atom.to_string(id)

    if String.starts_with?(id_str, "sentinel_tag_") do
      qtype = id_str |> String.replace_prefix("sentinel_tag_", "") |> String.to_existing_atom()
      new_state = on_sentinel_tag(state, qtype, uid, String.to_integer(index_str))
      {:noreply, new_state}
    else
      # Non-sentinel two-capture trigger — not used by CommandQueue.
      {:noreply, state}
    end
  end

  # ---------------------------------------------------------------------------
  # PubSub subscriptions
  # ---------------------------------------------------------------------------

  # Fires on each server-direction prompt. Iterates all 14 queue types and
  # fires any READY queue with pending entries. If conn_pid is nil (no active
  # connection), the event is a no-op.
  oc_subscribe(:eclipse_prompt)

  @doc false
  def on_prompt(%{conn_pid: _prompt_conn_pid}, %{conn_pid: nil} = state) do
    {:ok, state}
  end

  def on_prompt(%{conn_pid: _prompt_conn_pid}, state) do
    new_state = process_all_ready(state, state.conn_pid)
    {:ok, new_state}
  end

  # Caches the active connection pid in state so sentinel match handlers and
  # fire_entry have access to it without receiving it in the trigger envelope.
  oc_subscribe(:eclipse_connection_up)

  @doc false
  def on_connection_up(%{conn_pid: conn_pid}, state) do
    {:ok, %{state | conn_pid: conn_pid}}
  end

  # Clears all queue state on connection teardown. Queued entries are abandoned —
  # they are stale relative to a new connection session.
  oc_subscribe(:eclipse_connection_down)

  @doc false
  def on_connection_down(_payload, state) do
    {:ok, reset_all_queues(%{state | conn_pid: nil})}
  end

  # ---------------------------------------------------------------------------
  # Declarative trigger matches
  # ---------------------------------------------------------------------------

  # Game-echo: "[EqBal Queue]: <cmd>" — SENDING -> WAITING for standard queues.
  # The game sends this echo when it begins executing the queued command.
  # `immediate` has no [Queue]: echo (it fires directly); for immediate, the
  # sentinel-start trigger drives SENDING -> WAITING instead.
  oc_match({:line, ~r/^\[(?<qname>[A-Za-z!]+) Queue\]: (?<text>.+)$/})

  @doc false
  def on_queue_run(
        %Eclipse.MatchContext{merged: %{match: %{qname: qname}}},
        _seg,
        _conn_pid,
        state
      ) do
    new_state = on_game_echo(state, queue_name_to_atom(qname))
    {:ok, new_state}
  end

  def on_queue_run(_captures, _seg, _conn_pid, state), do: {:ok, state}

  # Throttle: reset the in-flight queue(s) to :ready when the server rate-limits
  # the connection. The in-flight entry is dropped and the queue re-enters :ready —
  # the entry is lost, and the BT engine will re-queue if needed.
  # Heuristic: reset all queues currently in :sending or :waiting with an
  # in-flight current_uid (the throttle line doesn't name the specific queue).
  oc_match({:line, ~r/^Error: You have reached 50 commands a second/})

  @doc false
  def on_throttle(_captures, _seg, _conn_pid, state) do
    new_state = reset_throttled_queues(state)
    {:ok, new_state}
  end

  # Death: clear all 14 queues on character death. The game sends
  # Char.Events.Death when the character dies; all pending commands are
  # irrelevant until the character recovers. The exact GMCP package name
  # is the single string in this oc_match — no other code path touches it.
  oc_match({:gmcp, "Char.Events.Death"}, :server)

  @doc false
  def on_death(_captures, _seg, _conn_pid, state) do
    {:ok, reset_all_queues(state)}
  end

  # ---------------------------------------------------------------------------
  # Private — sentinel FSM transitions
  # ---------------------------------------------------------------------------

  # SENDING -> WAITING: the game has begun executing the entry.
  defp on_sentinel_start(state, qtype, uid) do
    %QueueState{} = qs = state.queues[qtype]

    if qs.current_uid == uid and qs.fsm == :sending do
      new_qs = %QueueState{qs | fsm: :waiting}
      %{state | queues: Map.put(state.queues, qtype, new_qs)}
    else
      # Stale sentinel (e.g., after a clear/reset) — ignore silently.
      state
    end
  end

  # WAITING -> READY: the last command in the entry has been echoed back.
  # Records the completed tag index. When all expected indices are tagged,
  # transitions to :ready, clears the uid_table entry, and publishes completion.
  defp on_sentinel_tag(state, qtype, uid, index) do
    %QueueState{} = qs = state.queues[qtype]

    case Map.get(qs.uid_table, uid) do
      nil ->
        # Stale sentinel (e.g., after a clear/reset) — ignore silently.
        state

      entry ->
        updated_tags = MapSet.put(entry.tags, index)
        updated_entry = %{entry | tags: updated_tags}
        expected_count = length(entry.commands)
        all_tagged = MapSet.size(updated_tags) >= expected_count

        if all_tagged do
          publish_queue_complete(qtype, uid, state.conn_pid)

          new_qs = %QueueState{
            qs
            | fsm: :ready,
              current_uid: nil,
              uid_table: Map.delete(qs.uid_table, uid)
          }

          %{state | queues: Map.put(state.queues, qtype, new_qs)}
        else
          # Not all commands tagged yet — update the tags in uid_table.
          new_uid_table = Map.put(qs.uid_table, uid, updated_entry)
          new_qs = %QueueState{qs | uid_table: new_uid_table}
          %{state | queues: Map.put(state.queues, qtype, new_qs)}
        end
    end
  end

  # SENDING -> WAITING: game echo drives standard queue FSM transition.
  # The [Queue]: echo precedes the sentinel-start for standard queues.
  defp on_game_echo(state, nil), do: state

  defp on_game_echo(state, qtype) do
    %QueueState{} = qs = state.queues[qtype]

    if qs.fsm == :sending do
      new_qs = %QueueState{qs | fsm: :waiting}
      %{state | queues: Map.put(state.queues, qtype, new_qs)}
    else
      state
    end
  end

  # ---------------------------------------------------------------------------
  # Private — throttle and death handlers
  # ---------------------------------------------------------------------------

  # Resets all queues currently in :sending or :waiting (in-flight) to :ready.
  # The throttle line doesn't name the specific queue; all in-flight queues
  # are suspect since the rate limit means recently sent commands may be dropped.
  defp reset_throttled_queues(state) do
    new_queues =
      Map.new(state.queues, fn {qtype, raw_qs} ->
        %QueueState{} = qs = raw_qs

        if qs.fsm in [:sending, :waiting] and qs.current_uid != nil do
          {qtype, %QueueState{qs | fsm: :ready, current_uid: nil, uid_table: %{}}}
        else
          {qtype, qs}
        end
      end)

    %{state | queues: new_queues}
  end

  # Rebuilds all 14 queue states to the initial :ready/empty configuration.
  # Used by on_death/4 and on_connection_down/2.
  defp reset_all_queues(state) do
    new_queues =
      Map.new(@all_types, fn {qtype, prefix} ->
        {qtype,
         %QueueState{
           type: qtype,
           prefix: prefix,
           fsm: :ready,
           entries: :queue.new(),
           current_uid: nil,
           uid_table: %{}
         }}
      end)

    %{state | queues: new_queues}
  end

  # ---------------------------------------------------------------------------
  # Private — PubSub completion
  # ---------------------------------------------------------------------------

  defp publish_queue_complete(qtype, uid, conn_pid) do
    Events.publish(:aetolia_queue_complete, %{
      qtype: qtype,
      uid: uid,
      conn_pid: conn_pid
    })
  end

  # ---------------------------------------------------------------------------
  # Private — queue fire logic
  # ---------------------------------------------------------------------------

  # Iterates all 14 queue types and fires any that are READY with entries.
  defp process_all_ready(state, conn_pid) do
    Enum.reduce(Map.keys(@all_types), state, fn qtype, acc_state ->
      qs = acc_state.queues[qtype]

      if qs.fsm == :ready and not :queue.is_empty(qs.entries) do
        fire_head(acc_state, qtype, conn_pid)
      else
        acc_state
      end
    end)
  end

  # Dequeues the head entry, wraps it, fires it, and transitions the queue FSM
  # to :sending.
  defp fire_head(state, qtype, conn_pid) do
    %QueueState{} = qs = state.queues[qtype]
    {{:value, entry}, new_entries} = :queue.out(qs.entries)

    uid = entry.uid
    wrapped = wrap_entry(entry.commands, qtype, uid, state.sep, state.amnesia)

    prefix = resolve_prefix(qtype, entry.opts)
    fire_entry(conn_pid, prefix, wrapped)

    new_qs = %QueueState{
      qs
      | fsm: :sending,
        entries: new_entries,
        current_uid: uid,
        uid_table: Map.put(qs.uid_table, uid, entry)
    }

    %{state | queues: Map.put(state.queues, qtype, new_qs)}
  end

  # Resolves the wire prefix for a queue type at fire time.
  #
  # - immediate: nil prefix — commands sent directly, no "queue immediate" prepend
  # - axes: "queue axes2" when opts.both == true, else "queue axes"
  # - free: reads balance-state ETS; picks "queue eq" or "queue bal";
  #         falls back to "queue eqbal" when ETS is unavailable (balance plugin not running)
  # - all others: use the static @all_types prefix
  defp resolve_prefix(:immediate, _opts), do: nil

  defp resolve_prefix(:axes, opts) do
    if opts[:both], do: "queue axes2", else: "queue axes"
  end

  defp resolve_prefix(:free, _opts) do
    [{_, eq_remaining}] = :ets.lookup(@phase9_balance_table, :eq)
    [{_, bal_remaining}] = :ets.lookup(@phase9_balance_table, :bal)
    if eq_remaining <= bal_remaining, do: "queue eq", else: "queue bal"
  rescue
    # ETS table absent (balance plugin not running) or missing keys — fall back to eqbal.
    _ -> "queue eqbal"
  end

  defp resolve_prefix(qtype, _opts) do
    @all_types[qtype]
  end

  # Builds the sentinel-wrapped command string for a queue entry.
  #
  # Formula:
  #
  #   touch amnesia (optional, controlled by amnesia toggle)
  #   echo <q-{qtype}-{uid}>
  #   {cmd0}
  #   echo <q-{qtype}-{uid}-0>
  #   {cmd1}
  #   echo <q-{qtype}-{uid}-1>
  #   ...
  #
  # All parts are joined with `sep` (default " && ").
  defp wrap_entry(commands, qtype, uid, sep, amnesia) do
    amnesia_part =
      if amnesia[qtype], do: ["touch amnesia"], else: []

    sentinel_start = ["echo <q-#{qtype}-#{uid}>"]

    cmd_parts =
      commands
      |> Enum.with_index()
      |> Enum.flat_map(fn {cmd, i} -> [cmd, "echo <q-#{qtype}-#{uid}-#{i}>"] end)

    parts = amnesia_part ++ sentinel_start ++ cmd_parts
    Enum.join(parts, sep)
  end

  # Fires a wrapped command to the server socket via ConnectionHandler.inject/2.
  # Source is :client — the queue is acting as a command originator, not
  # forwarding server data.
  defp fire_entry(conn_pid, prefix, wrapped_text) do
    line_text = if prefix, do: "#{prefix} #{wrapped_text}", else: wrapped_text
    seg = Segment.line(line_text, line_text, :client)
    ConnectionHandler.inject(conn_pid, seg)
  end

  # ---------------------------------------------------------------------------
  # Private — sentinel trigger registration
  # ---------------------------------------------------------------------------

  # Registers imperative gag+notify triggers for all 14 queue types.
  # Called from eclipse_init/1 for restart durability (CLAUDE.md invariant).
  # Sentinel id atoms are built from @all_types keys only — never from runtime
  # input (atom-table security invariant from CLAUDE.md).
  defp register_sentinel_triggers do
    Enum.each(Map.keys(@all_types), fn qtype ->
      # Sentinel-start: matches "<q-eqbal-abcd>" — gags echo + notifies this process.
      Triggers.register(%Trigger{
        id: :"sentinel_start_#{qtype}",
        source: :line,
        direction: :server,
        pattern: Regex.compile!("^<q-#{qtype}-(?<uid>[a-z0-9]+)>$"),
        effect: :gag,
        notify: self(),
        owner: self()
      })

      # Sentinel-tag: matches "<q-eqbal-abcd-0>" — gags echo + notifies this process.
      Triggers.register(%Trigger{
        id: :"sentinel_tag_#{qtype}",
        source: :line,
        direction: :server,
        pattern: Regex.compile!("^<q-#{qtype}-(?<uid>[a-z0-9]+)-(?<index>\\d+)>$"),
        effect: :gag,
        notify: self(),
        owner: self()
      })
    end)
  end

  # ---------------------------------------------------------------------------
  # Private — queue name lookup
  # ---------------------------------------------------------------------------

  # Maps the game's "[EqBal Queue]:" display name to a queue type atom.
  # Closed lookup over @all_types — returns nil for unknown names (ignored).
  # String.to_existing_atom/1 is safe here because the target atoms are
  # already in the atom table from @all_types keys.
  @queue_name_map %{
    "EqBal" => :eqbal,
    "Eq" => :eq,
    "Bal" => :bal,
    "Tree" => :tree,
    "Focus" => :focus,
    "Pill" => :pill,
    "Pipe" => :pipe,
    "Poultice" => :poultice,
    "Elixir" => :elixir,
    "Anabiotic" => :anabiotic,
    "Ability" => :ability,
    "Axes" => :axes
  }

  defp queue_name_to_atom(name) when is_binary(name), do: @queue_name_map[name]
  defp queue_name_to_atom(_), do: nil

  # ---------------------------------------------------------------------------
  # Private — uid generation
  # ---------------------------------------------------------------------------

  # Generates a 4-character lowercase base32 uid for sentinel markers.
  # Base.encode32/2 uses the RFC 4648 alphabet (A-Z, 2-7); after
  # String.downcase/1 the output is [a-z2-7]{4} — digits 0, 1, 8, 9 never
  # appear. Uses :crypto.strong_rand_bytes for collision safety across
  # concurrent queues.
  defp gen_uid do
    :crypto.strong_rand_bytes(3)
    |> Base.encode32(padding: false)
    |> String.downcase()
    |> String.slice(0, 4)
  end
end
