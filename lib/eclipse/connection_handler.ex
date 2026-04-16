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
  # server_bytes (negotiation responses) → server_socket.
  # client_bytes (text + GMCP re-encoded) → client_socket.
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
  def handle_info({:tcp, socket, data}, %{client_socket: socket} = state) do
    case :gen_tcp.send(state.server_socket, data) do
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

  # Avoid sending empty binaries to the socket — some transports treat <<>> as a no-op
  # but it is cleaner to skip the call entirely.
  defp send_if_nonempty(_transport, _socket, <<>>), do: :ok
  defp send_if_nonempty(transport, socket, bytes), do: transport.send(socket, bytes)

  # Process events emitted by TelnetParser.feed/2 for the server direction.
  # Returns {new_line_buffer, [%DataUnit{}], server_bytes, client_bytes}.
  #
  # server_bytes: telnet negotiation responses (DO/DONT/WILL/WONT) — must go to server_socket.
  # client_bytes: re-encoded text and GMCP subneg data — must go to client_socket.
  #
  # Mixing these into one binary and sending to the client socket is a protocol error:
  # the server would never receive DO GMCP and would not enable GMCP or MCCP2 (D-01).
  defp process_server_events(events, state) do
    # Accumulate unit lists in reverse with [new_units | units_acc] to avoid O(n²)
    # list appends inside the reduce. Flatten and reverse once after the reduce.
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

              # GA is absorbed by the proxy — not forwarded to client (proxy absorbs prompt signals)
              {new_lb, [prompt_units | units_acc], server_bytes, client_bytes}

            {:command, :eor, nil} ->
              {new_lb, prompt_units} = Eclipse.LineBuffer.flush_as_prompt(lb)
              # EOR is absorbed by the proxy — not forwarded to client
              {new_lb, [prompt_units | units_acc], server_bytes, client_bytes}

            {:subneg, @gmcp, payload} ->
              # T-02-04-02: Rescue Jason.DecodeError — a malformed GMCP payload must not
              # crash ConnectionHandler. Log it and skip forwarding this message.
              gmcp_client_bytes =
                try do
                  msg = Eclipse.GmcpParser.parse(payload)
                  Logger.debug("GMCP: #{inspect(msg)}")
                  # Re-encode for client: IAC SB GMCP <payload> IAC SE
                  <<@iac, @sb, @gmcp>> <> payload <> <<@iac, @se>>
                rescue
                  e in Jason.DecodeError ->
                    Logger.warning(
                      "Eclipse: malformed GMCP JSON — #{Exception.message(e)} — skipping"
                    )

                    <<>>
                end

              {lb, units_acc, server_bytes, client_bytes <> gmcp_client_bytes}

            {:command, :will, opt} ->
              # Server announces a capability — respond with DO (accept) or DONT (refuse).
              # Response goes to SERVER socket (D-01: independent negotiation).
              response = negotiate_server_will(opt)
              {lb, units_acc, server_bytes <> response, client_bytes}

            {:command, :do, opt} ->
              # Server requests the proxy to enable a capability — respond WILL or WONT.
              # Response goes to SERVER socket (D-01).
              response = negotiate_server_do(opt)
              {lb, units_acc, server_bytes <> response, client_bytes}

            {:command, :wont, _opt} ->
              # Server declining — no response needed
              {lb, units_acc, server_bytes, client_bytes}

            {:command, :dont, _opt} ->
              # Server telling us to stop — no response needed
              {lb, units_acc, server_bytes, client_bytes}

            {:command, _cmd, _opt} ->
              # Other unrecognised commands — drop silently
              {lb, units_acc, server_bytes, client_bytes}
          end
        end
      )

    {final_lb, Enum.concat(Enum.reverse(units_acc)), server_bytes, client_bytes}
  end

  # Respond to server WILL <opt>: send DO for supported options, DONT for unknown.
  # Supported server options (proxy will agree to):
  #   GMCP  (0xC9 = 201) — structured data channel
  #   MCCP2 (0x56 = 86)  — compression (TelnetParser activates decompression in-band)
  #   EOR   (0xEF = 239) — prompt detection signal
  # DO GMCP
  defp negotiate_server_will(@gmcp), do: <<@iac, @cmd_do, @gmcp>>
  # DO MCCP2
  defp negotiate_server_will(@mccp2), do: <<@iac, @cmd_do, @mccp2>>
  # DO EOR
  defp negotiate_server_will(@eor), do: <<@iac, @cmd_do, @eor>>
  # DONT <opt>
  defp negotiate_server_will(opt) when is_integer(opt) and opt in 0..255,
    do: <<@iac, @cmd_dont, opt>>

  # Respond to server DO <opt>: send WILL for options we advertise, WONT for others.
  # Options the proxy will advertise to the server:
  #   TTYPE (0x18 = 24) — terminal type (server may request this)
  #   NAWS  (0x1F = 31) — window size (server may request this)
  # WILL TTYPE
  defp negotiate_server_do(@ttype), do: <<@iac, @will, @ttype>>
  # WILL NAWS
  defp negotiate_server_do(@naws), do: <<@iac, @will, @naws>>
  # WONT <opt>
  defp negotiate_server_do(opt) when is_integer(opt) and opt in 0..255, do: <<@iac, @wont, opt>>
end
