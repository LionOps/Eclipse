defmodule Eclipse.ConnectionHandler do
  @moduledoc """
  Ranch protocol handler + GenServer.
  Owns one client socket (Ranch-managed) and one server socket (gen_tcp).

  Architecture decisions implemented here:
    D-01: Single GenServer owns both the client socket and the server socket. One process = one connection.
    D-02: Server connection established in init/1, after Ranch hands off the client socket
          (Ranch only calls start_link/3 after a client has connected)
    D-03: Client disconnect → {:stop, :normal, state} → terminate/2 closes both sides
    D-06: Server disconnect → same clean shutdown path as client disconnect
    D-07: No client notification on server drop (Phase 1)

  Phase 5.2 Plan 06 (Reqs 1, 2, 5, 6) — middleware-chain wiring:
    * `init/1` caches `server_chain` and `client_chain` (D-20). Each chain is
      `[{module, ets_table_or_nil}]` from `Eclipse.PluginManager.middleware_chain/1`.
    * `init/1` registers under `Eclipse.PluginRegistry` key `:middleware_chain_changed`
      so PluginManager's `Registry.dispatch/3` reaches this process on every
      plugin load/unload/:DOWN event (D-20).
    * `{:chain_changed, :server | :client}` handle_info clauses refresh the
      relevant cached chain.
    * Per-segment hot path: `Chain.run(state.<dir>_chain, segment)`
      runs IN the ConnectionHandler process — NO GenServer hop (D-07). Forward
      decision: `Eclipse.Segment.gagged?/1` is the only gate (Req. 6); the chain
      runner itself is gag-blind (every stage runs regardless of flags).
    * Pitfall 9: prompt segments re-emit `IAC GA` or `IAC EOR` after the segment
      bytes — the parser's terminator choice is preserved via the `:eor`
      advisory flag on the prompt segment (D-18 leaves flags open).

  Removed (Plan 06 — Req. 1, Req. 2, D-05/D-06/D-17):
    * The Phase 5/5.1 in-pipeline run_server/2 and run_client/2 call sites
    * The historical text-prefix proxy command path (Req. 2 + SEED-001)
    * Connection lifecycle notify hooks (D-05/D-06 — deferred to Phase 7
      PubSub lifecycle redesign)
    * The standalone GMCP dispatch path (D-17 — GMCP unifies into the
      Segment flow)
    * Plan 02's transient `Eclipse.Segment` adapter shims to the deleted
      DataUnit / Message structs

  Critical pattern: :proc_lib.spawn_link + :gen_server.enter_loop
    Ranch calls start_link/3 and expects {:ok, pid} immediately.
    :ranch.handshake/1 blocks until the acceptor releases the socket.
    Calling handshake inside GenServer.init/1 causes a deadlock.
    Solution: spawn via :proc_lib, call handshake in the spawned process,
    then enter the GenServer loop manually.

  Error handling (from cross-AI review):
    - :gen_tcp.connect failure → close client socket, log error, exit(:normal)
      Client is not left hanging; Ranch cleans up the acceptor slot.
    - {:tcp_error, socket, reason} → log reason at :warning, {:stop, reason, state}
      terminate/2 closes both sockets unconditionally regardless of stop reason.
  """

  use GenServer
  use Eclipse.Telnet
  require Logger
  @behaviour :ranch_protocol

  alias Eclipse.Middleware.Chain

  # Ranch calls this. Must return {:ok, pid} immediately.
  @impl :ranch_protocol
  def start_link(ref, transport, opts) do
    {:ok, :proc_lib.spawn_link(__MODULE__, :init, [{ref, transport, opts}])}
  end

  @doc """
  Raw proxy injection per D-10/D-11. Encodes the segment and writes to the
  appropriate socket WITHOUT running through the middleware chain.

  Routing:
    * `seg.source == :server` → write to client socket (proxy → client)
    * `seg.source == :client` → write to server socket (proxy → MUD)

  Phase 6 — single proxy-injection primitive used by `Eclipse.Plugins.Ping`
  (D-12) and any future `Eclipse.*` GMCP command handler. Cross-plugin
  coordination via PubSub events (Phase 7).

  Implementation: `send/2` to a dead pid is a no-op in BEAM (T-06-01 accept) —
  the message is silently dropped. `send/2` is asynchronous, so this returns
  `:ok` immediately; the actual encode + socket write happens in the conn
  pid's `handle_info({:inject, seg}, state)` clause.
  """
  @spec inject(pid(), Eclipse.Segment.t()) :: :ok
  def inject(conn_pid, %Eclipse.Segment{} = seg) when is_pid(conn_pid) do
    send(conn_pid, {:inject, seg})
    :ok
  end

  # Called by proc_lib — NOT by GenServer machinery.
  # Safe to call :ranch.handshake/1 here (no GenServer init deadlock).
  # @impl true suppresses the "callback not annotated" warning; init/1 is defined by
  # GenServer but we call it manually via proc_lib rather than through start_link.
  @impl GenServer
  def init({ref, transport, _opts}) do
    # handshake can fail with {:error, :closed} on aborted connections (port scans, etc).
    # controlling_process can fail if the socket closes between handshake and ownership transfer.
    # Use with/else to handle both cleanly — exit(:normal) so Ranch does not log a protocol crash.
    with {:ok, client_socket} <- :ranch.handshake(ref),
         :ok <- transport.controlling_process(client_socket, self()) do
      # Transfer socket ownership to this process so {:tcp, ...} messages
      # arrive here rather than at the Ranch acceptor process.
      :ok = transport.setopts(client_socket, active: :once)

      mud_host = Application.fetch_env!(:eclipse, :mud_host)
      mud_port = Application.fetch_env!(:eclipse, :mud_port)

      case :gen_tcp.connect(
             String.to_charlist(mud_host),
             mud_port,
             [:binary, {:packet, :raw}, {:active, :once}, {:nodelay, true}],
             5_000
           ) do
        {:ok, server_socket} ->
          Logger.info("Eclipse: client connected, proxying to #{mud_host}:#{mud_port}")

          # D-20: Subscribe to chain-rebuild broadcasts. PluginManager calls
          # Registry.dispatch(Eclipse.PluginRegistry, :middleware_chain_changed, ...)
          # on every plugin load/unload/:DOWN event for a middleware module;
          # we receive `{:chain_changed, :server | :client}` and refresh the
          # appropriate cached chain. Process.whereis guard rationale: in tests
          # PluginRegistry may not be running.
          #
          # CR-01: register FIRST, then proactively self-send chain-refresh
          # messages, then read the cached chain. This is race-free under all
          # interleavings:
          #
          #   * If a rebuild fires AFTER Registry.register, the broadcast
          #     reaches our mailbox; the next handle_info cycle picks it up.
          #   * If a rebuild fires BEFORE the read, the read sees the post-
          #     rebuild state, and the proactive self-send only causes one
          #     redundant (idempotent) refresh.
          #   * If a rebuild interleaves between the read and enter_loop,
          #     it lands in the mailbox and is processed before any segment
          #     traffic.
          #
          # The previous order (register, then read with no proactive send)
          # left a narrow window where a rebuild that landed AFTER the read
          # but whose broadcast ENUMERATED THIS PID before Registry.register
          # committed could be dropped — leaving the cache stale with a dead
          # middleware module pid. The proactive self-sends close that hole.
          if Process.whereis(Eclipse.PluginRegistry) do
            Registry.register(Eclipse.PluginRegistry, :middleware_chain_changed, nil)
            send(self(), {:chain_changed, :server})
            send(self(), {:chain_changed, :client})
          end

          # D-20: Cache the chains at init time. Each chain is the sorted
          # [{module, ets_table_or_nil}] list returned by
          # PluginManager.middleware_chain/1. fetch_chain/1 short-circuits to
          # [] when PluginManager is not running (tests).
          server_chain = fetch_chain(:server)
          client_chain = fetch_chain(:client)

          state = %{
            client_socket: client_socket,
            server_socket: server_socket,
            transport: transport,
            server_parser: %Eclipse.TelnetParser{},
            # Phase 6 Plan 06 Task 2 NOW USES this previously-placeholder field
            # to feed client-direction telnet bytes through TelnetParser before
            # LineBuffer + GmcpParser dispatch.
            client_parser: %Eclipse.TelnetParser{},
            line_buffer: %Eclipse.LineBuffer{},
            # Phase 6 D-06 — client-direction LineBuffer in :client mode splits
            # client bytes on `\n` or `\r\n` and emits one
            # %Segment{type: :line, source: :client, terminator: ...} per
            # complete command so aliases (Phase 6 STR-06) can match against
            # complete commands rather than raw byte chunks.
            client_line_buffer: %Eclipse.LineBuffer{source: :client},
            server_chain: server_chain,
            client_chain: client_chain
          }

          # Enter the GenServer loop manually.
          # Equivalent to GenServer.start_link returning {:ok, pid}.
          :gen_server.enter_loop(__MODULE__, [], state)

        {:error, reason} ->
          Logger.warning(
            "Eclipse: failed to connect to MUD server #{mud_host}:#{mud_port} — #{inspect(reason)}"
          )

          transport.close(client_socket)
          # Exit normally so Ranch does not treat this as a crash.
          # The acceptor slot is freed and the listener is ready for the next client.
          exit(:normal)
      end
    else
      # Handshake or controlling_process failed (e.g. port scan, aborted connection).
      # Exit normally — Ranch does not log a protocol crash for exit(:normal).
      {:error, _reason} -> exit(:normal)
    end
  end

  # Server → Client: data arriving from the MUD server.
  # Routes bytes through TelnetParser.feed/2, dispatches events via process_server_events/2.
  # process_server_events/2 returns {new_lb, segments, server_bytes, raw_passthrough_bytes}.
  # server_bytes: only MCCP2 DO response — proxy intercepts compression, everything else
  #               is handled transparently by the client negotiating directly with the server.
  # raw_passthrough_bytes: telnet command/subneg bytes re-encoded verbatim (IAC WILL,
  #               GMCP subneg, etc.) — these flow to the client unchanged. Segment-typed
  #               events (line/prompt/gmcp) flow through the cached middleware chain
  #               and are forwarded only when not gagged (Req. 6).
  # @impl GenServer annotates the callback name, not individual clauses — all four
  # handle_info/2 clauses below belong to the same GenServer callback.
  @impl GenServer
  def handle_info({:tcp, socket, data}, %{server_socket: socket} = state) do
    case Eclipse.TelnetParser.feed(state.server_parser, data) do
      {:error, :decompression_bomb, new_server_parser} ->
        Logger.warning("Eclipse: decompression bomb from server — closing connection")
        {:stop, :decompression_bomb, %{state | server_parser: new_server_parser}}

      {new_server_parser, events} ->
        {new_line_buffer, segments, server_bytes, raw_passthrough_bytes} =
          process_server_events(events, state)

        client_bytes = run_chain_and_emit(segments, raw_passthrough_bytes, state.server_chain)

        with :ok <- send_if_nonempty(state.transport, state.server_socket, server_bytes),
             :ok <- send_if_nonempty(state.transport, state.client_socket, client_bytes) do
          # Phase 05.3 D-21 (IN-01) — unify with the client-direction site at
          # line ~213 below. Ranch's transport delegates to :inet.setopts/2 in
          # production; tests that mock state.transport now get consistent
          # calls regardless of which side sent the data.
          :ok = state.transport.setopts(socket, active: :once)

          {:noreply, %{state | server_parser: new_server_parser, line_buffer: new_line_buffer}}
        else
          {:error, reason} ->
            Logger.warning("Eclipse: send failed — #{inspect(reason)}, shutting down")
            {:stop, reason, state}
        end
    end
  end

  # Client → Server: data arriving from the MUD client (e.g., Mudlet).
  #
  # Phase 6 Plan 06 Task 2 (BLOCKER #3 lift from Plan 07): client bytes flow
  # through state.client_parser FIRST (Eclipse.TelnetParser feeds the same FSM
  # the server-direction path uses). process_client_events/2 reduces the emitted
  # events into segments — `:text` events feed state.client_line_buffer (D-06)
  # and emit `:line` segments; `:subneg @gmcp` events feed Eclipse.GmcpParser
  # with a `source: :client` override (D-08) and emit `:gmcp` segments. All
  # other telnet events are logged at debug level (M-4 — REVIEWS) and dropped.
  #
  # Both segment kinds flow through state.client_chain (Plan 04A's bidirectional
  # dispatcher). Non-gagged segments encode via Segment.encode/1 and write to
  # state.server_socket. The LineBuffer holds partial-line bytes until the next
  # `\n` or `\r\n` — deliberate semantic change vs 5.2 so aliases (STR-06) see
  # complete commands.
  def handle_info({:tcp, socket, data}, %{client_socket: socket} = state) do
    case Eclipse.TelnetParser.feed(state.client_parser, data) do
      {:error, :decompression_bomb, new_client_parser} ->
        # Client-direction MCCP2 not expected; treat as fatal (T-06-05 mitigate).
        Logger.warning("Eclipse: client-direction decompression bomb, shutting down")
        {:stop, :decompression_bomb, %{state | client_parser: new_client_parser}}

      {new_client_parser, events} ->
        {new_client_lb, segments, raw_passthrough_bytes} = process_client_events(events, state)
        out_bytes = run_client_chain_and_emit(segments, raw_passthrough_bytes, state.client_chain)

        case send_if_nonempty(:gen_tcp, state.server_socket, out_bytes) do
          :ok ->
            :ok = state.transport.setopts(socket, active: :once)

            {:noreply,
             %{state | client_parser: new_client_parser, client_line_buffer: new_client_lb}}

          {:error, reason} ->
            Logger.warning("Eclipse: server send failed — #{inspect(reason)}, shutting down")
            {:stop, reason, state}
        end
    end
  end

  # Either socket closed — clean shutdown (D-03, D-06)
  def handle_info({:tcp_closed, _socket}, state) do
    Logger.info("Eclipse: connection closed, shutting down")
    {:stop, :normal, state}
  end

  # Either socket error — log and shut down (review consensus)
  # Unhandled :tcp_error would silently accumulate in the process mailbox.
  def handle_info({:tcp_error, _socket, reason}, state) do
    Logger.warning("Eclipse: socket error — #{inspect(reason)}, shutting down")
    {:stop, reason, state}
  end

  # Plan 06 (D-20): refresh cached chain on PluginManager broadcast.
  def handle_info({:chain_changed, :server}, state) do
    {:noreply, %{state | server_chain: fetch_chain(:server)}}
  end

  def handle_info({:chain_changed, :client}, state) do
    {:noreply, %{state | client_chain: fetch_chain(:client)}}
  end

  # Phase 6 D-10 / D-11 — proxy-injection raw write path. Bypasses both
  # server_chain and client_chain entirely. Cross-plugin coordination via
  # PubSub (Phase 7), not chain re-entry.

  # server-direction segment = client-bound (proxy → client write).
  # encode_with_terminator/1 handles :prompt re-emission of IAC GA / IAC EOR
  # and :line per-segment terminator (L-4 — delegates to Segment.encode/1).
  def handle_info({:inject, %Eclipse.Segment{source: :server} = seg}, state) do
    bytes = encode_with_terminator(seg)

    case send_if_nonempty(state.transport, state.client_socket, bytes) do
      :ok ->
        {:noreply, state}

      {:error, reason} ->
        Logger.warning(
          "Eclipse: inject (server-bound) send failed — #{inspect(reason)}, shutting down"
        )

        {:stop, reason, state}
    end
  end

  # client-direction segment = server-bound (proxy → MUD write).
  # Segment.encode/1 honors :terminator on :line segments (D-07) so client-direction
  # injected commands round-trip the user's chosen terminator (typically `\n`).
  def handle_info({:inject, %Eclipse.Segment{source: :client} = seg}, state) do
    bytes = Eclipse.Segment.encode(seg)

    case send_if_nonempty(:gen_tcp, state.server_socket, bytes) do
      :ok ->
        {:noreply, state}

      {:error, reason} ->
        Logger.warning(
          "Eclipse: inject (client-bound) send failed — #{inspect(reason)}, shutting down"
        )

        {:stop, reason, state}
    end
  end

  # Close both sockets and zlib contexts on shutdown.
  # terminate/2 is called regardless of stop reason (normal, error, or tcp_error reason).
  # Map.get guards against early termination before state is fully initialized (e.g., if
  # server connection fails during init before parser keys are set).
  @impl GenServer
  def terminate(reason, state) do
    # T-02-02-02 / T-02-04-05 resource cleanup: close zlib inflate contexts if MCCP2 was active.
    # :zlib contexts are NIF resources and are not automatically garbage collected.
    # Failure to close them on repeated reconnects will exhaust BEAM's NIF handle pool.
    if Map.get(state, :server_parser) do
      if state.server_parser.zlib, do: :zlib.close(state.server_parser.zlib)
    end

    if Map.get(state, :client_parser) do
      if state.client_parser.zlib, do: :zlib.close(state.client_parser.zlib)
    end

    case state do
      %{transport: transport, client_socket: client, server_socket: server} ->
        transport.close(client)
        :gen_tcp.close(server)

      _ ->
        :ok
    end

    Logger.info("Eclipse: ConnectionHandler terminating — #{inspect(reason)}")
    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # D-20: cache fetcher. Tests do not start PluginManager — return [] gracefully.
  defp fetch_chain(direction) when direction in [:server, :client] do
    if Process.whereis(Eclipse.PluginManager) do
      Eclipse.PluginManager.middleware_chain(direction)
    else
      []
    end
  end

  # Run each segment through the chain, then concatenate emit-bytes for non-gagged
  # segments. Gagged segments contribute zero bytes (Req. 6). The chain runner
  # itself is gag-blind — every stage runs regardless of flags (Pitfall 4).
  defp run_chain_and_emit(segments, raw_passthrough_bytes, chain) do
    Enum.reduce(segments, raw_passthrough_bytes, fn seg, acc ->
      new_seg = Chain.run(chain, seg)

      if Eclipse.Segment.gagged?(new_seg) do
        acc
      else
        acc <> encode_with_terminator(new_seg)
      end
    end)
  end

  # Phase 6 Plan 06 Task 1 — client-direction analogue of run_chain_and_emit/3.
  # Each complete-command segment runs through the chain; non-gagged segments
  # encode via Segment.encode/1 (which honors per-segment :terminator).
  #
  # raw_passthrough_bytes carries client-emitted telnet negotiation bytes
  # (IAC WILL/WONT/DO/DONT, unknown subnegs) that must reach the MUD verbatim.
  # The accumulator starts with these bytes so they precede any segment-encoded
  # output in the resulting wire stream.
  defp run_client_chain_and_emit(segments, raw_passthrough_bytes, chain) do
    Enum.reduce(segments, raw_passthrough_bytes, fn seg, acc ->
      new_seg = Chain.run(chain, seg)

      if Eclipse.Segment.gagged?(new_seg) do
        acc
      else
        acc <> Eclipse.Segment.encode(new_seg)
      end
    end)
  end

  # Pitfall 9: prompt segments must be re-terminated on the wire — IAC GA (0xF9) or
  # IAC EOR (0xEF) per the parser's :eor advisory flag.
  defp encode_with_terminator(%Eclipse.Segment{type: :prompt} = seg) do
    terminator =
      if MapSet.member?(seg.flags, :eor) do
        # IAC EOR — 0xFF 0xEF
        <<255, 239>>
      else
        # IAC GA — 0xFF 0xF9
        <<255, 249>>
      end

    Eclipse.Segment.encode(seg) <> terminator
  end

  # L-4 (REVIEWS): :line segments delegate to Segment.encode/1 which honors the
  # per-segment :terminator field (Plan 02 contract). Previously this clause did
  # not exist explicitly and relied on the catch-all below; making it explicit
  # documents that injected :line segments honor their terminator at the call site.
  defp encode_with_terminator(%Eclipse.Segment{type: :line} = seg),
    do: Eclipse.Segment.encode(seg)

  # Catch-all: :gmcp segments wrap IAC SB GMCP ... IAC SE via Segment.encode/1; any
  # future segment kinds added to the Segment struct should grow their own clause
  # above if they need post-encode terminator handling.
  defp encode_with_terminator(%Eclipse.Segment{} = seg), do: Eclipse.Segment.encode(seg)

  # Avoid sending empty binaries to the socket — some transports treat <<>> as a no-op
  # but it is cleaner to skip the call entirely.
  defp send_if_nonempty(_transport, _socket, <<>>), do: :ok
  defp send_if_nonempty(transport, socket, bytes), do: transport.send(socket, bytes)

  # Process events emitted by TelnetParser.feed/2 for the server direction.
  # Returns {new_line_buffer, [%Eclipse.Segment{}], server_bytes, raw_passthrough_bytes}.
  #
  # Transparent proxy design: most server bytes are forwarded to the client verbatim
  # (raw_passthrough_bytes). Line/prompt/gmcp events are wrapped in
  # `%Eclipse.Segment{}` and flow through the middleware chain in
  # `run_chain_and_emit/3` — they're emitted only when not gagged.
  #
  # The only exception is MCCP2: the proxy intercepts compression at the TCP layer.
  # WILL MCCP2 and SB MCCP2 SE must never reach the client — it would try to decompress
  # an already-decompressed stream. The proxy responds DO MCCP2 to the server itself.
  # server_bytes only ever contains the MCCP2 DO response for this reason.
  defp process_server_events(events, state) do
    {final_lb, segments_acc, server_bytes, raw_passthrough_bytes} =
      Enum.reduce(
        events,
        {state.line_buffer, [], <<>>, <<>>},
        fn event, {lb, segs_acc, server_bytes, raw_bytes} ->
          case event do
            {:text, text} ->
              {new_lb, new_segments} = Eclipse.LineBuffer.feed(lb, text)
              # Bytes flow exclusively via segments. LineBuffer holds partial-line
              # bytes until \r\n, IAC GA, or IAC EOR arrives, then emits a :line
              # or :prompt segment that the chain runner re-encodes onto
              # client_bytes. The previous "raw-pass partial bytes" branch caused
              # double emission: the partial bytes were forwarded immediately AND
              # later included in the prompt/line segment when the terminator
              # arrived. (Live regression: Aetolia's "What is your password? " +
              # IAC GA appeared twice in Mudlet.)
              {new_lb, [new_segments | segs_acc], server_bytes, raw_bytes}

            {:command, :ga, nil} ->
              {new_lb, prompt_segments} = Eclipse.LineBuffer.flush_as_prompt(lb)
              # No complete prompt to flush — emit a bare IAC GA so the client still
              # receives the prompt-end signal.
              raw_bytes =
                if prompt_segments == [] do
                  raw_bytes <> <<@iac, @ga>>
                else
                  raw_bytes
                end

              # Tag the prompt segment so encode_with_terminator/1 re-emits IAC GA
              # (Pitfall 9). The :eor flag is absent → GA terminator.
              {new_lb, [prompt_segments | segs_acc], server_bytes, raw_bytes}

            {:command, :eor, nil} ->
              {new_lb, prompt_segments} = Eclipse.LineBuffer.flush_as_prompt(lb)
              # Tag each emitted prompt with the :eor advisory flag (D-18 — flags is
              # an open MapSet) so encode_with_terminator/1 re-emits IAC EOR
              # (Pitfall 9).
              tagged =
                Enum.map(prompt_segments, fn
                  %Eclipse.Segment{type: :prompt} = seg ->
                    %{seg | flags: MapSet.put(seg.flags, :eor)}

                  other ->
                    other
                end)

              raw_bytes =
                if tagged == [] do
                  raw_bytes <> <<@iac, @eor>>
                else
                  raw_bytes
                end

              {new_lb, [tagged | segs_acc], server_bytes, raw_bytes}

            {:command, :will, @mccp2} ->
              # MCCP2 exception: proxy intercepts compression. Respond DO to server,
              # do NOT forward — client must not see compression negotiation.
              {lb, segs_acc, server_bytes <> <<@iac, @cmd_do, @mccp2>>, raw_bytes}

            {:command, :will, opt} ->
              {lb, segs_acc, server_bytes, raw_bytes <> encode_command(@will, opt)}

            {:command, :do, opt} ->
              {lb, segs_acc, server_bytes, raw_bytes <> encode_command(@cmd_do, opt)}

            {:command, :wont, opt} ->
              {lb, segs_acc, server_bytes, raw_bytes <> encode_command(@wont, opt)}

            {:command, :dont, opt} ->
              {lb, segs_acc, server_bytes, raw_bytes <> encode_command(@cmd_dont, opt)}

            {:command, cmd, opt} ->
              # Unknown command — cannot re-encode without the original byte value; drop.
              # This is the only deliberately-information-losing path in
              # process_server_events/2; making it the sole inline arm makes
              # the loss visible. (See D-22 — the four known-command arms now
              # use encode_command/2; this fall-through stays bare.) IN-01:
              # log at debug level (mirrors the M-4 client-side pattern in
              # process_client_events/2) so plugin authors see unknown
              # server-direction commands during development.
              Logger.debug(
                "eclipse: dropping unknown server-direction command #{inspect(cmd)} #{inspect(opt)}"
              )

              {lb, segs_acc, server_bytes, raw_bytes}

            {:subneg, @gmcp, payload} ->
              # Plan 06: GMCP segments flow through the middleware chain like
              # any other segment. TriggerDispatcher (priority 100) reads
              # `:eclipse_triggers_gmcp` and dispatches matches via send/2 to
              # subscribed plugin pids. The GMCP segment is then encoded and
              # forwarded to the client iff not gagged.
              segment = Eclipse.GmcpParser.parse(payload)
              Logger.debug("GMCP: #{inspect(segment)}")
              {lb, [[segment] | segs_acc], server_bytes, raw_bytes}

            {:subneg, @mccp2, _payload} ->
              # Should not reach here — TelnetParser activates decompression inline.
              # Drop: client must not see MCCP2 signals.
              {lb, segs_acc, server_bytes, raw_bytes}

            {:subneg, opt, payload} ->
              # ME-04 — RFC 855 §3: escape literal IAC bytes inside the
              # subneg payload so an embedded 0xFF doesn't prematurely
              # terminate the subneg on the wire.
              encoded =
                <<@iac, @sb, opt>> <> Eclipse.Segment.escape_iac(payload) <> <<@iac, @se>>

              {lb, segs_acc, server_bytes, raw_bytes <> encoded}
          end
        end
      )

    # segs_acc is a list of LISTS — each element is a [%Segment{} | ...] chunk emitted
    # by one event branch. Enum.reverse restores event order (prepend accumulation);
    # Enum.concat flattens one level into a single flat [%Segment{}] list.
    {final_lb, Enum.concat(Enum.reverse(segments_acc)), server_bytes, raw_passthrough_bytes}
  end

  # Phase 05.3 D-22 (IN-02) — IAC-prefixed telnet command encoder. Wraps the
  # `<<@iac, command_byte, opt>>` byte construction so the four known-command
  # arms in process_server_events/2 don't duplicate the literal. The unknown-
  # command branch stays inline because it deliberately drops the information;
  # making it the only call site without encode_command/2 makes the loss visible.
  defp encode_command(cmd, opt) when is_integer(cmd) and is_integer(opt) do
    <<@iac, cmd, opt>>
  end

  # Phase 6 Plan 06 Task 2 (BLOCKER #3 lift from Plan 07) — process events
  # emitted by TelnetParser.feed/2 for the CLIENT direction. Mirrors
  # process_server_events/2 on a smaller scale; v1 only handles `:text` (line
  # buffering for `@eclipse_alias` complete-command match material) and `:subneg @gmcp`
  # (client-emitted Eclipse.* GMCP packages dispatched via the bidirectional
  # TriggerDispatcher with source: :client).
  #
  # Returns {new_line_buffer, [%Eclipse.Segment{}]}. There is NO server_bytes
  # or raw_passthrough_bytes accumulator on the client direction — the
  # LineBuffer holds partial-lines per D-06 (deliberate behavioral change vs
  # 5.2 — aliases need complete commands).
  defp process_client_events(events, state) do
    # WR-06: prepend-then-reverse to avoid O(N^2) list concatenation when a
    # client packet carries many lines (Mudlet often buffers multiple commands
    # into a single TCP write). Mirrors the server-direction strategy in
    # process_server_events/2 (segs_acc is a list of LISTS reversed + concat'd
    # at the end). Here we keep a single flat reversed list because both
    # branches that emit segments do so in well-defined per-event order.
    #
    # raw_passthrough_bytes carries telnet negotiation bytes that must reach
    # the MUD verbatim (IAC WILL/WONT/DO/DONT, unknown subnegs). Without this
    # accumulator the client's negotiation responses (IAC DO GMCP, IAC DO ECHO,
    # IAC WILL TTYPE, etc.) never reach the server, leaving the MUD in a
    # half-open negotiation state. MCCP2 is intercepted — the proxy never
    # forwards client-side compression negotiation to either direction.
    {final_lb, segs_acc, raw_bytes} =
      Enum.reduce(events, {state.client_line_buffer, [], <<>>}, fn event, {lb, segs, raw} ->
        case event do
          {:text, text} ->
            {new_lb, new_segs} = Eclipse.LineBuffer.feed(lb, text)
            # new_segs is already in emit order; reverse-prepend each onto
            # the accumulator so the final Enum.reverse restores order.
            {new_lb, Enum.reduce(new_segs, segs, fn s, acc -> [s | acc] end), raw}

          {:subneg, @gmcp, payload} ->
            # GMCP — parse with source: :client override (D-08). The parser
            # defaults to source: :server; client-emitted Eclipse.* packages
            # must dispatch through the client-direction trigger buckets.
            # T-06-06 mitigation: the override is unconditional — there is no
            # path for a client-direction GMCP segment to leak into the
            # server-direction chain.
            %Eclipse.Segment{} = gmcp_seg = Eclipse.GmcpParser.parse(payload)
            client_gmcp = %{gmcp_seg | source: :client}
            {lb, [client_gmcp | segs], raw}

          {:command, :will, @mccp2} ->
            # MCCP2 exception: proxy intercepts compression negotiation. The
            # client should never see/initiate MCCP2 since the proxy's TelnetParser
            # owns the zlib context. Drop with a debug log.
            Logger.debug("eclipse: dropping client-direction IAC WILL MCCP2 (proxy-intercepted)")
            {lb, segs, raw}

          {:command, :do, @mccp2} ->
            Logger.debug("eclipse: dropping client-direction IAC DO MCCP2 (proxy-intercepted)")
            {lb, segs, raw}

          {:command, cmd, opt} when cmd in [:will, :wont, :do, :dont] and is_integer(opt) ->
            # Forward the client's negotiation response to the MUD. Without
            # this branch, IAC DO GMCP / IAC DO ECHO / IAC WILL TTYPE / etc.
            # never reach the server — the MUD thinks the client never
            # confirmed the option. (Live regression: Aetolia's GMCP feed was
            # silent because Mudlet's IAC DO GMCP was being dropped here.)
            {lb, segs, raw <> encode_command(command_byte(cmd), opt)}

          {:subneg, opt, payload} when is_integer(opt) and is_binary(payload) ->
            # Forward unknown subnegotiations verbatim (TTYPE response, NAWS,
            # MSDP, MSP, etc.). The proxy is transparent for any subneg it
            # doesn't specifically intercept (GMCP — handled above; MCCP2 —
            # not expected from client direction).
            # ME-04 — RFC 855 §3: escape literal IAC bytes in the payload.
            encoded =
              <<@iac, @sb, opt>> <> Eclipse.Segment.escape_iac(payload) <> <<@iac, @se>>

            {lb, segs, raw <> encoded}

          {:command, ga_or_eor, nil} when ga_or_eor in [:ga, :eor] ->
            # IAC GA / IAC EOR are server→client prompt-end signals. A client
            # sending them is unusual; drop with a debug log rather than
            # forwarding (would confuse the MUD's own prompt logic).
            Logger.debug("eclipse: dropping client-direction prompt signal: #{inspect(event)}")

            {lb, segs, raw}

          _ ->
            Logger.debug("eclipse: dropping unknown client-direction event: #{inspect(event)}")
            {lb, segs, raw}
        end
      end)

    {final_lb, Enum.reverse(segs_acc), raw_bytes}
  end

  # Inverse of TelnetParser's command tag → byte mapping. Used by
  # process_client_events/2 when forwarding the client's negotiation
  # responses to the MUD via raw_passthrough_bytes.
  defp command_byte(:will), do: @will
  defp command_byte(:wont), do: @wont
  defp command_byte(:do), do: @cmd_do
  defp command_byte(:dont), do: @cmd_dont
end
