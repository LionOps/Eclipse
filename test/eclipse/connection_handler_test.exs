defmodule Eclipse.ConnectionHandlerTest.FailTransport do
  @behaviour Eclipse.Transport
  def send(_socket, _data), do: {:error, :closed}
  def setopts(_socket, _opts), do: :ok
  def close(_socket), do: :ok
  def controlling_process(_socket, _pid), do: :ok
end

defmodule Eclipse.ConnectionHandlerTest do
  use ExUnit.Case, async: false
  import Mox

  @moduledoc """
  Tests for Eclipse.ConnectionHandler.
  Uses real localhost TCP sockets (integration-style unit tests).
  A mock MUD server is started on a random port; the proxy config is
  overridden to point to it.
  """

  setup do
    # Start a mock MUD server on a random port
    {:ok, server_listen_socket} =
      :gen_tcp.listen(0, [:binary, {:packet, :raw}, {:active, false}, {:reuseaddr, true}])

    {:ok, server_port} = :inet.port(server_listen_socket)

    # Point config to mock server
    Application.put_env(:eclipse, :mud_host, "127.0.0.1")
    Application.put_env(:eclipse, :mud_port, server_port)

    on_exit(fn ->
      :gen_tcp.close(server_listen_socket)
      Application.put_env(:eclipse, :mud_host, "aetolia.com")
      Application.put_env(:eclipse, :mud_port, 23)
    end)

    %{server_listen_socket: server_listen_socket, server_port: server_port}
  end

  test "listener starts and accepts a TCP connection on the configured port" do
    # NET-01: Ranch listener is running (supervised by Eclipse.Supervisor)
    assert Process.whereis(Eclipse.Supervisor) != nil
    proxy_port = get_proxy_port()

    {:ok, client_socket} =
      :gen_tcp.connect({127, 0, 0, 1}, proxy_port, [:binary, {:active, false}])

    assert is_port(client_socket)
    :gen_tcp.close(client_socket)
  end

  test "handler connects to MUD server after client connects", %{
    server_listen_socket: server_listen_socket
  } do
    # NET-02, D-02: server connection is deferred until client connects
    proxy_port = get_proxy_port()

    {:ok, client_socket} =
      :gen_tcp.connect({127, 0, 0, 1}, proxy_port, [:binary, {:active, false}])

    # Mock server should receive the connection
    {:ok, _server_socket} = :gen_tcp.accept(server_listen_socket, 1_000)

    :gen_tcp.close(client_socket)
  end

  test "client disconnect triggers clean shutdown", %{server_listen_socket: server_listen_socket} do
    proxy_port = get_proxy_port()

    {:ok, client_socket} =
      :gen_tcp.connect({127, 0, 0, 1}, proxy_port, [:binary, {:active, false}])

    {:ok, _server_socket} = :gen_tcp.accept(server_listen_socket, 1_000)

    :gen_tcp.close(client_socket)

    # Give handler time to process tcp_closed
    Process.sleep(100)

    # Supervisor still running — listener ready for next connection
    assert Process.whereis(Eclipse.Supervisor) != nil
  end

  test "server disconnect triggers clean shutdown", %{server_listen_socket: server_listen_socket} do
    proxy_port = get_proxy_port()

    {:ok, client_socket} =
      :gen_tcp.connect({127, 0, 0, 1}, proxy_port, [:binary, {:active, false}])

    {:ok, server_conn_socket} = :gen_tcp.accept(server_listen_socket, 1_000)

    :gen_tcp.close(server_conn_socket)

    Process.sleep(100)

    assert Process.whereis(Eclipse.Supervisor) != nil
    :gen_tcp.close(client_socket)
  end

  test "server connect failure closes client socket and stops handler cleanly" do
    # Review consensus: connect failure must not leave client hanging.
    # Point config at a port with no listener — connect will be refused immediately.
    {:ok, dead_socket} = :gen_tcp.listen(0, [])
    {:ok, dead_port} = :inet.port(dead_socket)
    :gen_tcp.close(dead_socket)

    Application.put_env(:eclipse, :mud_host, "127.0.0.1")
    Application.put_env(:eclipse, :mud_port, dead_port)

    proxy_port = get_proxy_port()

    # Client connects to proxy; proxy tries (and fails) to reach MUD server
    case :gen_tcp.connect({127, 0, 0, 1}, proxy_port, [:binary, {:active, false}], 2_000) do
      {:ok, client_socket} ->
        # Proxy should close the client socket after connect failure
        # The client will see :tcp_closed or the recv will return {:error, :closed}
        result = :gen_tcp.recv(client_socket, 0, 2_000)
        assert result == {:error, :closed} or match?({:ok, _}, result)
        :gen_tcp.close(client_socket)

      {:error, :econnrefused} ->
        # Acceptable: handler may have closed before client connected
        :ok
    end

    # Supervisor must still be running — handler exited normally, not crashed
    Process.sleep(100)
    assert Process.whereis(Eclipse.Supervisor) != nil
  end

  test ":tcp_error stops the handler cleanly and supervisor remains", %{
    server_listen_socket: server_listen_socket
  } do
    # Review consensus: {:tcp_error, socket, reason} must stop the handler, not silently
    # accumulate the message in the mailbox. Inject a synthetic :tcp_error into a live
    # handler process and assert it terminates.
    proxy_port = get_proxy_port()

    {:ok, client_socket} =
      :gen_tcp.connect({127, 0, 0, 1}, proxy_port, [:binary, {:active, false}])

    {:ok, _server_conn_socket} = :gen_tcp.accept(server_listen_socket, 1_000)

    # Wait for Ranch to have exactly one connection (this test's).
    # Previous tests may leave a connection draining asynchronously; retry until settled.
    handler_pid =
      Enum.find_value(1..20, fn _ ->
        case :ranch.procs(Eclipse.Listener, :connections) do
          [pid] -> pid
          _ -> Process.sleep(50) && nil
        end
      end)

    assert is_pid(handler_pid), "expected exactly one Ranch connection, got stale entries"
    ref = Process.monitor(handler_pid)

    # Send a synthetic :tcp_error — bypasses the real socket, exercises the clause directly.
    send(handler_pid, {:tcp_error, client_socket, :etimedout})

    # Handler must exit within a short timeout.
    assert_receive {:DOWN, ^ref, :process, ^handler_pid, _reason}, 1_000

    # Supervisor must still be running — handler exited without crashing the tree.
    assert Process.whereis(Eclipse.Supervisor) != nil
  end

  test "server-to-client send failure stops handler" do
    # Unit test: call handle_info/2 directly with a transport that always fails on send.
    # Covers the {:error, reason} branch in the server→client forwarding path.
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listener)
    {:ok, server_socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, client_socket} = :gen_tcp.accept(listener, 1_000)
    :gen_tcp.close(listener)

    state = %{
      client_socket: client_socket,
      server_socket: server_socket,
      transport: Eclipse.ConnectionHandlerTest.FailTransport,
      server_parser: %Eclipse.TelnetParser{},
      client_parser: %Eclipse.TelnetParser{},
      line_buffer: %Eclipse.LineBuffer{}
    }

    assert {:stop, :closed, _state} =
             Eclipse.ConnectionHandler.handle_info({:tcp, server_socket, "data"}, state)

    :gen_tcp.close(server_socket)
    :gen_tcp.close(client_socket)
  end

  test "client-to-server send failure stops handler" do
    # Unit test: call handle_info/2 directly with a closed server socket so :gen_tcp.send fails.
    # Covers the {:error, reason} branch in the client→server forwarding path (lines 117-118).
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listener)
    {:ok, server_socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, client_socket} = :gen_tcp.accept(listener, 1_000)
    :gen_tcp.close(listener)
    :gen_tcp.close(server_socket)

    state = %{
      client_socket: client_socket,
      server_socket: server_socket,
      transport: Eclipse.ConnectionHandlerTest.FailTransport
    }

    assert {:stop, :closed, ^state} =
             Eclipse.ConnectionHandler.handle_info({:tcp, client_socket, "data"}, state)

    :gen_tcp.close(client_socket)
  end

  describe "parser integration" do
    setup do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      {:ok, server_socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, client_socket} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)

      state = %{
        client_socket: client_socket,
        server_socket: server_socket,
        transport: Eclipse.MockTransport,
        server_parser: %Eclipse.TelnetParser{},
        client_parser: %Eclipse.TelnetParser{},
        line_buffer: %Eclipse.LineBuffer{}
      }

      on_exit(fn ->
        :gen_tcp.close(server_socket)
        :gen_tcp.close(client_socket)
      end)

      %{state: state}
    end

    test "server bytes containing plain text are forwarded to client socket", %{state: state} do
      plain_text = "Hello from server\r\n"

      Eclipse.MockTransport
      |> expect(:send, fn socket, ^plain_text ->
        # Must be the CLIENT socket, not the server socket
        assert socket == state.client_socket
        :ok
      end)

      {:noreply, new_state} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.server_socket, plain_text},
          state
        )

      assert %Eclipse.TelnetParser{} = new_state.server_parser
      assert %Eclipse.LineBuffer{} = new_state.line_buffer
    end

    test "server IAC GA is forwarded to client", %{state: state} do
      Eclipse.MockTransport
      |> expect(:send, fn socket, <<255, 249>> ->
        assert socket == state.client_socket
        :ok
      end)

      {:noreply, _new_state} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.server_socket, <<255, 249>>}, state)
    end

    test "server IAC EOR is forwarded to client", %{state: state} do
      Eclipse.MockTransport
      |> expect(:send, fn socket, <<255, 239>> ->
        assert socket == state.client_socket
        :ok
      end)

      {:noreply, _new_state} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.server_socket, <<255, 239>>}, state)
    end

    test "server GMCP subneg is re-encoded and forwarded to client", %{state: state} do
      payload = "Char.Vitals {}"
      gmcp_data = <<255, 250, 0xC9>> <> payload <> <<255, 240>>
      expected_client = <<255, 250, 0xC9>> <> payload <> <<255, 240>>

      Eclipse.MockTransport
      |> expect(:send, fn socket, ^expected_client ->
        assert socket == state.client_socket
        :ok
      end)

      {:noreply, _new_state} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.server_socket, gmcp_data}, state)
    end

    test "malformed GMCP JSON is rescued and does not crash handler", %{state: state} do
      # Payload with invalid JSON — rescue should log and return <<>>, no send
      gmcp_data = <<255, 250, 0xC9>> <> "Char.Vitals {bad json" <> <<255, 240>>

      {:noreply, _new_state} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.server_socket, gmcp_data}, state)
    end

    test "server IAC WONT is forwarded to client", %{state: state} do
      Eclipse.MockTransport
      |> expect(:send, fn socket, <<255, 252, 0x01>> ->
        assert socket == state.client_socket
        :ok
      end)

      {:noreply, _new_state} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.server_socket, <<255, 252, 0x01>>},
          state
        )
    end

    test "server IAC DONT is forwarded to client", %{state: state} do
      Eclipse.MockTransport
      |> expect(:send, fn socket, <<255, 254, 0x01>> ->
        assert socket == state.client_socket
        :ok
      end)

      {:noreply, _new_state} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.server_socket, <<255, 254, 0x01>>},
          state
        )
    end

    test "unrecognised IAC command is dropped silently", %{state: state} do
      {:noreply, _new_state} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.server_socket, <<255, 241>>}, state)
    end

    test "server WILL MCCP2 causes DO MCCP2 to be sent to server socket", %{state: state} do
      Eclipse.MockTransport
      |> expect(:send, fn socket, <<255, 253, 0x56>> ->
        assert socket == state.server_socket
        :ok
      end)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.server_socket, <<255, 251, 0x56>>},
          state
        )
    end

    test "server WILL EOR is forwarded to client", %{state: state} do
      Eclipse.MockTransport
      |> expect(:send, fn socket, <<255, 251, 0xEF>> ->
        assert socket == state.client_socket
        :ok
      end)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.server_socket, <<255, 251, 0xEF>>},
          state
        )
    end

    test "server WILL unknown option is forwarded to client", %{state: state} do
      Eclipse.MockTransport
      |> expect(:send, fn socket, <<255, 251, 0x7F>> ->
        assert socket == state.client_socket
        :ok
      end)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.server_socket, <<255, 251, 0x7F>>},
          state
        )
    end

    test "server DO TTYPE is forwarded to client", %{state: state} do
      Eclipse.MockTransport
      |> expect(:send, fn socket, <<255, 253, 0x18>> ->
        assert socket == state.client_socket
        :ok
      end)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.server_socket, <<255, 253, 0x18>>},
          state
        )
    end

    test "server DO NAWS is forwarded to client", %{state: state} do
      Eclipse.MockTransport
      |> expect(:send, fn socket, <<255, 253, 0x1F>> ->
        assert socket == state.client_socket
        :ok
      end)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.server_socket, <<255, 253, 0x1F>>},
          state
        )
    end

    test "server DO unknown option is forwarded to client", %{state: state} do
      Eclipse.MockTransport
      |> expect(:send, fn socket, <<255, 253, 0x7F>> ->
        assert socket == state.client_socket
        :ok
      end)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.server_socket, <<255, 253, 0x7F>>},
          state
        )
    end

    test "decompression bomb from server stops handler", %{state: state} do
      # Activate MCCP2 first (no transport.send — server_bytes and client_bytes are empty)
      {:noreply, mccp2_state} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.server_socket, <<255, 250, 0x56, 255, 240>>},
          state
        )

      assert mccp2_state.server_parser.zlib != nil

      # Create > 1MB decompressible payload
      bomb = :zlib.compress(:binary.copy(<<0x61>>, 1_100_000))

      assert {:stop, :decompression_bomb, _} =
               Eclipse.ConnectionHandler.handle_info(
                 {:tcp, mccp2_state.server_socket, bomb},
                 mccp2_state
               )
    end

    test "terminate/2 closes open zlib context without raising", %{state: state} do
      z = :zlib.open()
      :zlib.inflateInit(z)
      state_with_zlib = %{state | server_parser: %Eclipse.TelnetParser{zlib: z}}

      Eclipse.MockTransport
      |> expect(:close, fn _ -> :ok end)

      assert :ok = Eclipse.ConnectionHandler.terminate(:normal, state_with_zlib)
    end

    test "server IAC WILL GMCP is forwarded to client", %{state: state} do
      Eclipse.MockTransport
      |> expect(:send, fn socket, <<255, 251, 201>> ->
        assert socket == state.client_socket
        :ok
      end)

      {:noreply, _new_state} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.server_socket, <<255, 251, 201>>},
          state
        )
    end
  end

  defp get_proxy_port do
    case :ranch.get_port(Eclipse.Listener) do
      port when is_integer(port) -> port
      _ -> Application.fetch_env!(:eclipse, :listen_port)
    end
  end
end
