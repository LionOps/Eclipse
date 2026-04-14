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
  """

  use GenServer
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
      transport.setopts(client_socket, active: :once)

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
            transport: transport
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

  # Server → Client: data arriving from the MUD server
  # @impl GenServer annotates the callback name, not individual clauses — all four
  # handle_info/2 clauses below belong to the same GenServer callback.
  @impl GenServer
  def handle_info({:tcp, socket, data}, %{server_socket: socket} = state) do
    case state.transport.send(state.client_socket, data) do
      :ok ->
        # Server socket is plain gen_tcp (not Ranch-managed) — use :inet.setopts directly.
        :inet.setopts(socket, active: :once)
        {:noreply, state}

      {:error, reason} ->
        Logger.warning("Eclipse: client send failed — #{inspect(reason)}, shutting down")
        {:stop, reason, state}
    end
  end

  # Client → Server: data arriving from the MUD client (e.g., Mudlet)
  def handle_info({:tcp, socket, data}, %{client_socket: socket} = state) do
    case :gen_tcp.send(state.server_socket, data) do
      :ok ->
        state.transport.setopts(socket, active: :once)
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

  # Close both sockets on shutdown.
  # terminate/2 is called regardless of stop reason (normal, error, or tcp_error reason).
  # Pattern matching is safe here: terminate/2 is only ever called after enter_loop/3,
  # which only runs once all three state keys are present.
  @impl GenServer
  def terminate(_reason, %{transport: transport, client_socket: client, server_socket: server}) do
    transport.close(client)
    :gen_tcp.close(server)
    :ok
  end
end
