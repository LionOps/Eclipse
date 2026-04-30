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
          if Process.whereis(Eclipse.PluginRegistry) do
            Registry.register(Eclipse.PluginRegistry, :middleware_chain_changed, nil)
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
            # Phase 3 placeholder: client_parser will handle client→server telnet negotiation.
            # Initialized here so terminate/2 can close its zlib context unconditionally.
            client_parser: %Eclipse.TelnetParser{},
            line_buffer: %Eclipse.LineBuffer{},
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
  # Plan 06 (Req. 2 + SEED-001): no text-prefix proxy command interception. The
  # client bytes are wrapped in a `%Eclipse.Segment{type: :line, source: :client}`
  # and walked through the cached client chain (typically empty in 5.2).
  # Forward iff `Eclipse.Segment.gagged?/1` is false (Req. 6).
  #
  # Bytes are forwarded verbatim — Mudlet sends CRLF, so no re-terminator logic
  # is needed on the client direction. The future client→proxy command surface
  # is an outbound GMCP `Eclipse.*` package (Phase 6 STR-07).
  def handle_info({:tcp, socket, data}, %{client_socket: socket} = state) do
    # Use the canonical constructor rather than inline struct construction —
    # `Eclipse.Segment.line/3` carries `@dialyzer {:no_contracts}` so the
    # opaque `MapSet.new()` flag set passes static analysis. Inline
    # construction here bypassed that suppression and triggered a
    # call_without_opaque warning at the `Chain.run/2` call site.
    seg = Eclipse.Segment.line(data, data, :client)
    new_seg = Chain.run(state.client_chain, seg)

    out_bytes =
      if Eclipse.Segment.gagged?(new_seg) do
        <<>>
      else
        # raw_text is the on-the-wire form for client commands (no CRLF re-terminator
        # — Mudlet supplies it).
        new_seg.raw_text || <<>>
      end

    case send_if_nonempty(:gen_tcp, state.server_socket, out_bytes) do
      :ok ->
        :ok = state.transport.setopts(socket, active: :once)
        {:noreply, state}

      {:error, reason} ->
        Logger.warning("Eclipse: server send failed — #{inspect(reason)}, shutting down")
        {:stop, reason, state}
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

  # Pitfall 9: prompt segments must be re-terminated on the wire. The parser
  # observed either IAC GA (0xF9) or IAC EOR (0xEF) — that choice is preserved
  # on the segment via the `:eor` advisory flag (D-18 leaves flags open). Line
  # segments use Eclipse.Segment.encode/1 which appends CRLF per RFC 854; gmcp
  # segments use the same helper which wraps IAC SB GMCP ... IAC SE.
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

              # If LineBuffer emitted no complete lines (partial line held in buffer),
              # forward the original `text` bytes verbatim so the client still sees
              # streaming output. When complete lines come, they flow through the chain
              # via segs_acc and contribute their own bytes there — no double-emit.
              raw_bytes =
                if new_segments == [] do
                  raw_bytes <> text
                else
                  raw_bytes
                end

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

            {:command, _cmd, _opt} ->
              # Unknown command — cannot re-encode without the original byte value; drop.
              # This is the only deliberately-information-losing path in
              # process_server_events/2; making it the sole inline arm makes
              # the loss visible. (See D-22 — the four known-command arms now
              # use encode_command/2; this fall-through stays bare.)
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
              encoded = <<@iac, @sb, opt>> <> payload <> <<@iac, @se>>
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
end
