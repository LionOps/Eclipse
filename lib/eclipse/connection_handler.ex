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

  Phase 2: Server bytes are routed through TelnetParser.feed/2 before forwarding.
  Two TelnetParser.State{} instances (D-01), one LineBuffer (D-04). GMCP messages
  logged at debug (D-02). Negotiation responses (DO/WILL) go to server_socket;
  text and GMCP bytes go to client_socket.
  """

  use GenServer
  use Eclipse.Telnet
  require Logger
  @behaviour :ranch_protocol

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

          # Process.whereis guard rationale: ConnectionHandler tests do not start PluginManager,
          # so this guard lets existing tests pass without modification. In production, PluginManager
          # is always running (started before Listener in the supervision tree), so this branch is
          # always taken. The race window between whereis/0 and the cast is negligible: if
          # PluginManager crashes at this exact moment, the supervisor restarts it before any
          # connection could arrive — the :one_for_one tree guarantees this.
          #
          # Timing note: notify_connected fires BEFORE :gen_server.enter_loop completes. Any
          # messages sent BY plugins back TO ConnectionHandler (e.g. plugin sends a command) will
          # be queued in ConnectionHandler's mailbox and processed once enter_loop starts — no
          # messages are lost. This is safe OTP behavior: messages sent to a pid before the
          # process enters its receive loop are buffered in the mailbox.
          if Process.whereis(Eclipse.PluginManager) do
            Eclipse.PluginManager.notify_connected(self())
          end

          state = %{
            client_socket: client_socket,
            server_socket: server_socket,
            transport: transport,
            server_parser: %Eclipse.TelnetParser{},
            # Phase 3 placeholder: client_parser will handle client→server telnet negotiation.
            # Initialized here so terminate/2 can close its zlib context unconditionally.
            client_parser: %Eclipse.TelnetParser{},
            line_buffer: %Eclipse.LineBuffer{}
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
  # process_server_events/2 returns a 4-tuple: {lb, units, server_bytes, client_bytes}.
  # server_bytes: only MCCP2 DO response — proxy intercepts compression, everything else
  #               is handled transparently by the client negotiating directly with the server.
  # client_bytes: all server data re-encoded verbatim, minus MCCP2 signals.
  # @impl GenServer annotates the callback name, not individual clauses — all four
  # handle_info/2 clauses below belong to the same GenServer callback.
  @impl GenServer
  def handle_info({:tcp, socket, data}, %{server_socket: socket} = state) do
    case Eclipse.TelnetParser.feed(state.server_parser, data) do
      {:error, :decompression_bomb, new_server_parser} ->
        Logger.warning("Eclipse: decompression bomb from server — closing connection")
        {:stop, :decompression_bomb, %{state | server_parser: new_server_parser}}

      {new_server_parser, events} ->
        {new_line_buffer, _data_units, server_bytes, client_bytes} =
          process_server_events(events, state)

        with :ok <- send_if_nonempty(state.transport, state.server_socket, server_bytes),
             :ok <- send_if_nonempty(state.transport, state.client_socket, client_bytes) do
          :ok = :inet.setopts(socket, active: :once)

          {:noreply, %{state | server_parser: new_server_parser, line_buffer: new_line_buffer}}
        else
          {:error, reason} ->
            Logger.warning("Eclipse: send failed — #{inspect(reason)}, shutting down")
            {:stop, reason, state}
        end
    end
  end

  # Client → Server: data arriving from the MUD client (e.g., Mudlet)
  # Phase 4: check for proxy command prefix before forwarding to server (D-15/D-16).
  # Phase 6 STR-07 replaces this mechanism entirely — no durable API investment here.
  def handle_info({:tcp, socket, data}, %{client_socket: socket} = state) do
    if proxy_command?(data) do
      # Dispatch to plugins, do NOT forward to server
      if Process.whereis(Eclipse.PluginManager) do
        Eclipse.PluginManager.dispatch_command(String.trim(data))
      end

      :ok = state.transport.setopts(socket, active: :once)
      {:noreply, state}
    else
      case :gen_tcp.send(state.server_socket, data) do
        :ok ->
          :ok = state.transport.setopts(socket, active: :once)
          {:noreply, state}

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

    # See guard rationale in init/1 above.
    if Process.whereis(Eclipse.PluginManager) do
      Eclipse.PluginManager.notify_disconnected()
    end

    Logger.info("Eclipse: ConnectionHandler terminating — #{inspect(reason)}")
    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Phase 4 proxy command prefix (D-16: Phase 6 replaces this mechanism).
  # "#eclipse " (with trailing space) is unlikely to conflict with MUD input.
  defp proxy_command?(<<"#eclipse ", _rest::binary>>), do: true
  defp proxy_command?(_), do: false

  # Avoid sending empty binaries to the socket — some transports treat <<>> as a no-op
  # but it is cleaner to skip the call entirely.
  defp send_if_nonempty(_transport, _socket, <<>>), do: :ok
  defp send_if_nonempty(transport, socket, bytes), do: transport.send(socket, bytes)

  # Process events emitted by TelnetParser.feed/2 for the server direction.
  # Returns {new_line_buffer, [%DataUnit{}], server_bytes, client_bytes}.
  #
  # Transparent proxy design: all server data is forwarded to the client verbatim.
  # The client handles its own telnet negotiation — the proxy has no opinion.
  #
  # The only exception is MCCP2: the proxy intercepts compression at the TCP layer.
  # WILL MCCP2 and SB MCCP2 SE must never reach the client — it would try to decompress
  # an already-decompressed stream. The proxy responds DO MCCP2 to the server itself.
  # server_bytes only ever contains the MCCP2 DO response for this reason.
  defp process_server_events(events, state) do
    {final_lb, units_acc, server_bytes, client_bytes} =
      Enum.reduce(
        events,
        {state.line_buffer, [], <<>>, <<>>},
        fn event, {lb, units_acc, server_bytes, client_bytes} ->
          case event do
            {:text, text} ->
              {new_lb, new_units} = Eclipse.LineBuffer.feed(lb, text)
              {new_lb, [new_units | units_acc], server_bytes, client_bytes <> text}

            {:command, :ga, nil} ->
              {new_lb, prompt_units} = Eclipse.LineBuffer.flush_as_prompt(lb)
              {new_lb, [prompt_units | units_acc], server_bytes, client_bytes <> <<@iac, @ga>>}

            {:command, :eor, nil} ->
              {new_lb, prompt_units} = Eclipse.LineBuffer.flush_as_prompt(lb)
              {new_lb, [prompt_units | units_acc], server_bytes, client_bytes <> <<@iac, @eor>>}

            {:command, :will, @mccp2} ->
              # MCCP2 exception: proxy intercepts compression. Respond DO to server,
              # do NOT forward — client must not see compression negotiation.
              {lb, units_acc, server_bytes <> <<@iac, @cmd_do, @mccp2>>, client_bytes}

            {:command, :will, opt} ->
              {lb, units_acc, server_bytes, client_bytes <> <<@iac, @will, opt>>}

            {:command, :do, opt} ->
              {lb, units_acc, server_bytes, client_bytes <> <<@iac, @cmd_do, opt>>}

            {:command, :wont, opt} ->
              {lb, units_acc, server_bytes, client_bytes <> <<@iac, @wont, opt>>}

            {:command, :dont, opt} ->
              {lb, units_acc, server_bytes, client_bytes <> <<@iac, @cmd_dont, opt>>}

            {:command, _cmd, _opt} ->
              # Unknown command — cannot re-encode without the original byte value; drop.
              {lb, units_acc, server_bytes, client_bytes}

            {:subneg, @gmcp, payload} ->
              # Decode for proxy use (logging, future plugin dispatch).
              # T-02-04-02: malformed JSON must not crash; log and skip forwarding.
              gmcp_client_bytes =
                try do
                  msg = Eclipse.GmcpParser.parse(payload)
                  Logger.debug("GMCP: #{inspect(msg)}")
                  <<@iac, @sb, @gmcp>> <> payload <> <<@iac, @se>>
                rescue
                  e in Jason.DecodeError ->
                    Logger.warning(
                      "Eclipse: malformed GMCP JSON — #{Exception.message(e)} — skipping"
                    )

                    <<>>
                end

              {lb, units_acc, server_bytes, client_bytes <> gmcp_client_bytes}

            {:subneg, @mccp2, _payload} ->
              # Should not reach here — TelnetParser activates decompression inline.
              # Drop: client must not see MCCP2 signals.
              {lb, units_acc, server_bytes, client_bytes}

            {:subneg, opt, payload} ->
              encoded = <<@iac, @sb, opt>> <> payload <> <<@iac, @se>>
              {lb, units_acc, server_bytes, client_bytes <> encoded}
          end
        end
      )

    {final_lb, Enum.concat(Enum.reverse(units_acc)), server_bytes, client_bytes}
  end
end
