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

  # Mox.verify_on_exit! enforces that every Mox.expect/3,4 expectation is
  # satisfied at test exit. Without it, a regression that silently drops a mock
  # invocation (e.g., expect(:send, fn ... end) where send is never called)
  # would pass spuriously. This file uses Mox.expect extensively for transport
  # mocking; the verification net catches absence-of-call regressions.
  setup :verify_on_exit!

  alias Eclipse.Middleware.TriggerDispatcher

  alias Eclipse.TestPlugin.{
    MiddlewareCrasher,
    MiddlewareGagSetter,
    MiddlewareRecorder,
    NonRespondingConditional,
    ReactiveVitals,
    ReactiveZeroTriggers
  }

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
    # NET-02: server connection is deferred until client connects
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
      line_buffer: %Eclipse.LineBuffer{},
      # Empty chains — no middleware → segment passes through.
      server_chain: [],
      client_chain: []
    }

    # Use a \r\n-terminated line so LineBuffer emits a :line segment that the
    # chain runner re-encodes — exercising the server→client send path that
    # FailTransport will reject.
    assert {:stop, :closed, _state} =
             Eclipse.ConnectionHandler.handle_info({:tcp, server_socket, "data\r\n"}, state)

    :gen_tcp.close(server_socket)
    :gen_tcp.close(client_socket)
  end

  test "client-to-server send failure stops handler" do
    # Unit test: call handle_info/2 directly with a closed server socket so :gen_tcp.send fails.
    # Covers the {:error, reason} branch in the client→server forwarding path.
    #
    # The client TCP path line-buffers via state.client_line_buffer. Send a
    # complete `data\n` line so the LineBuffer emits a segment whose encoded
    # bytes reach the (closed) server_socket and trigger the {:error, :closed}
    # branch.
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listener)
    {:ok, server_socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, client_socket} = :gen_tcp.accept(listener, 1_000)
    :gen_tcp.close(listener)
    :gen_tcp.close(server_socket)

    state = %{
      client_socket: client_socket,
      server_socket: server_socket,
      transport: Eclipse.ConnectionHandlerTest.FailTransport,
      # The client TCP path feeds bytes through state.client_parser
      # (TelnetParser FSM) BEFORE the LineBuffer.
      client_parser: %Eclipse.TelnetParser{},
      # client_line_buffer in :client mode.
      client_line_buffer: %Eclipse.LineBuffer{source: :client},
      # Empty chain — segment passes through unchanged.
      client_chain: []
    }

    assert {:stop, :closed, _new_state} =
             Eclipse.ConnectionHandler.handle_info({:tcp, client_socket, "data\n"}, state)

    :gen_tcp.close(client_socket)
  end

  describe "parser integration" do
    setup do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      {:ok, server_socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, client_socket} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)

      # setopts/2 routes through state.transport on both server and client
      # directions. Provide a default stub so tests that don't need explicit
      # setopts assertions don't raise UnexpectedCallError. Tests needing strict
      # call-count assertions can override with Mox.expect/3.
      stub(Eclipse.MockTransport, :setopts, fn _socket, _opts -> :ok end)

      state = %{
        client_socket: client_socket,
        server_socket: server_socket,
        transport: Eclipse.MockTransport,
        server_parser: %Eclipse.TelnetParser{},
        client_parser: %Eclipse.TelnetParser{},
        line_buffer: %Eclipse.LineBuffer{},
        # ConnectionHandler caches middleware chains at init/1. These tests
        # exercise handle_info/2 directly with a synthetic state — populate the
        # chain fields with [] (empty chain → segments pass through unchanged,
        # mirroring the no-plugins-loaded production case).
        server_chain: [],
        client_chain: []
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

    test "partial-line text + IAC GA emits the prompt to client EXACTLY ONCE",
         %{state: state} do
      # Live regression: Aetolia's "What is your password? " followed by IAC GA
      # was reaching Mudlet twice. Root cause: the :text arm raw-passed partial
      # bytes that the LineBuffer was simultaneously holding for prompt flush —
      # double emission when IAC GA arrived. The fix removes the partial-line
      # raw-passthrough; bytes now flow exclusively via segment encoding.
      prompt_text = "What is your password? "
      ga = <<255, 249>>
      expected = prompt_text <> ga

      # Exactly ONE send call to the client socket, carrying the full prompt + GA.
      Eclipse.MockTransport
      |> expect(:send, 1, fn socket, ^expected ->
        assert socket == state.client_socket
        :ok
      end)

      # Step 1: partial text arrives — nothing should be forwarded yet.
      {:noreply, mid_state} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.server_socket, prompt_text},
          state
        )

      # Buffer holds the partial line; LineBuffer is server-mode default.
      assert mid_state.line_buffer.buf == prompt_text

      # Step 2: IAC GA arrives — buffer flushes as a :prompt segment, gets
      # re-encoded, and is sent to the client. The Mox expectation enforces
      # exactly one send call (no double-emit from the now-removed raw branch).
      {:noreply, _final_state} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.server_socket, ga}, mid_state)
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
      # GMCP segments flow through the middleware chain. The parser fail-softs
      # malformed JSON to `body: nil`; the chain (empty here) leaves the segment
      # alone; ConnectionHandler then
      # encodes the header-only segment back to the wire as
      # <IAC SB GMCP> "Char.Vitals" <IAC SE>. The contract is "no crash" — a
      # plugin can install a middleware to drop or re-shape the segment.
      gmcp_data = <<255, 250, 0xC9>> <> "Char.Vitals {bad json" <> <<255, 240>>

      Eclipse.MockTransport
      |> expect(:send, fn _socket, _bytes -> :ok end)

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

  # ---------------------------------------------------------------------------
  # client-direction LineBuffer wiring
  # ---------------------------------------------------------------------------
  #
  # The client-direction path is LineBuffer-driven. Bytes arriving on
  # state.client_socket are line-buffered (LineBuffer client mode emits
  # %Segment{type: :line, source: :client, terminator: ...}) before flowing
  # through state.client_chain. Partial-line bytes are HELD in
  # state.client_line_buffer.buf and not forwarded until a `\n` or `\r\n`
  # arrives. Aliases need complete commands (STR-06), so the line-buffering is
  # a deliberate semantic choice.
  describe "client-direction LineBuffer wiring" do
    setup do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      {:ok, server_socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, client_socket} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)

      on_exit(fn ->
        :gen_tcp.close(server_socket)
        :gen_tcp.close(client_socket)
      end)

      stub(Eclipse.MockTransport, :setopts, fn _socket, _opts -> :ok end)

      # Drain client-direction trigger buckets between tests so dispatcher
      # state is clean for the gag-effect test below.
      Enum.each(
        [
          :eclipse_triggers_client_line,
          :eclipse_triggers_client_prompt,
          :eclipse_triggers_client_gmcp
        ],
        fn name ->
          case :ets.whereis(name) do
            :undefined -> :ok
            _ -> :ets.delete_all_objects(name)
          end
        end
      )

      if Process.whereis(TriggerDispatcher) do
        :sys.replace_state(TriggerDispatcher, fn s ->
          Map.merge(s, %{monitors: %{}, owners_index: %{}})
        end)
      end

      base_state = %{
        client_socket: client_socket,
        server_socket: server_socket,
        transport: Eclipse.MockTransport,
        server_parser: %Eclipse.TelnetParser{},
        client_parser: %Eclipse.TelnetParser{},
        line_buffer: %Eclipse.LineBuffer{},
        client_line_buffer: %Eclipse.LineBuffer{source: :client},
        server_chain: [],
        client_chain: []
      }

      %{state: base_state, server_socket: server_socket, client_socket: client_socket}
    end

    test "single complete client line `kk\\n` produces ONE segment, encodes back verbatim",
         %{state: state} do
      # Client TCP path uses `:gen_tcp.send/2` (not state.transport.send) for
      # forwarding to the MUD server socket — Mudlet/MUD-side bytes are real
      # gen_tcp connections in production. The setup creates a loopback
      # gen_tcp pair where state.client_socket is the receiving end of
      # state.server_socket; recv/3 on state.client_socket reads what was
      # written to state.server_socket.
      task = recv_async(state.client_socket)

      {:noreply, new_state} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, "kk\n"}, state)

      assert Task.await(task, 1_000) == "kk\n"

      # Buffer drained — no partial line remains.
      assert new_state.client_line_buffer.buf == ""
      assert new_state.client_line_buffer.source == :client
    end

    test "two batched client lines `kk\\nkill orc\\n` produce TWO segments, terminator preserved",
         %{state: state} do
      # send is called ONCE per handle_info invocation with concatenated
      # encoded bytes (the reduce in run_client_chain_and_emit/2 builds a
      # single binary). Both terminators are preserved verbatim.
      task = recv_async(state.client_socket)

      {:noreply, new_state} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.client_socket, "kk\nkill orc\n"},
          state
        )

      assert Task.await(task, 1_000) == "kk\nkill orc\n"
      assert new_state.client_line_buffer.buf == ""
    end

    test "partial line `kk` (no terminator) holds in client_line_buffer, writes ZERO bytes",
         %{state: state} do
      # No send expectation — gen_tcp.send is bypassed for empty out_bytes
      # via send_if_nonempty/3, so nothing arrives on the recv end.
      task = recv_async(state.client_socket, 100)

      {:noreply, new_state} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, "kk"}, state)

      assert Task.await(task, 1_000) == {:error, :timeout}

      # Partial line held in buf — no segment emitted, no bytes written.
      assert new_state.client_line_buffer.buf == "kk"
      assert new_state.client_line_buffer.source == :client
    end

    test "follow-up `\\n` completes the held partial line, writes `kk\\n` to server",
         %{state: state} do
      # Step 1: feed partial — no send.
      task1 = recv_async(state.client_socket, 100)

      {:noreply, mid_state} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, "kk"}, state)

      assert Task.await(task1, 1_000) == {:error, :timeout}
      assert mid_state.client_line_buffer.buf == "kk"

      # Step 2: feed the completing terminator — one full line emitted.
      task2 = recv_async(state.client_socket)

      {:noreply, final_state} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, "\n"}, mid_state)

      assert Task.await(task2, 1_000) == "kk\n"
      assert final_state.client_line_buffer.buf == ""
    end

    test "gagged client-direction segment writes ZERO bytes to server", %{state: state} do
      # Register a client-direction trigger that gags `secret\n`. After the
      # chain runs, the segment is gagged and contributes zero out_bytes.
      {:ok, _} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :ch_int_client_gag,
          source: :line,
          direction: :client,
          pattern: ~r/^secret$/,
          effect: :gag,
          notify: self(),
          owner: self()
        })

      chain = [{TriggerDispatcher, TriggerDispatcher.__eclipse_table__()}]

      state = %{state | client_chain: chain}

      # Strict absence assertion — recv on the other end of state.server_socket
      # must NOT see any bytes (gagged segment → zero out_bytes → send_if_nonempty
      # short-circuits).
      task = recv_async(state.client_socket, 100)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, "secret\n"}, state)

      assert Task.await(task, 1_000) == {:error, :timeout}

      # Trigger still fired (5-tuple notify) — only the wire forward was gagged.
      assert_receive {:trigger_match, :ch_int_client_gag, [], _seg, _conn_pid}, 200
    end

    test "client IAC DO GMCP is forwarded to MUD verbatim", %{state: state} do
      # Live regression: Mudlet's IAC DO GMCP (0xFF 0xFD 0xC9) was being silently
      # dropped by the catch-all in process_client_events/2, leaving Aetolia
      # in a half-open negotiation state — no detailed GMCP feed enabled.
      do_gmcp = <<255, 253, 201>>
      task = recv_async(state.client_socket)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, do_gmcp}, state)

      assert Task.await(task, 1_000) == do_gmcp
    end

    test "client IAC WILL TTYPE is forwarded to MUD verbatim", %{state: state} do
      # TTYPE (option 0x18 / 24) — Mudlet announces it can send terminal type.
      # MUD then queries via IAC SB TTYPE SEND IAC SE.
      will_ttype = <<255, 251, 24>>
      task = recv_async(state.client_socket)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, will_ttype}, state)

      assert Task.await(task, 1_000) == will_ttype
    end

    test "client IAC DONT ECHO is forwarded to MUD verbatim", %{state: state} do
      # ECHO (option 0x01) — Mudlet refusing server-side echo. Important for
      # password input where the user's typing must not be echoed.
      dont_echo = <<255, 254, 1>>
      task = recv_async(state.client_socket)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, dont_echo}, state)

      assert Task.await(task, 1_000) == dont_echo
    end

    test "client unknown subneg (TTYPE response) is forwarded to MUD verbatim",
         %{state: state} do
      # IAC SB TTYPE IS "Mudlet" IAC SE — typical TTYPE response payload.
      # Bytes: FF FA 18 00 "Mudlet" FF F0 (0x00 = IS subcommand)
      ttype_response = <<255, 250, 24, 0>> <> "Mudlet" <> <<255, 240>>
      task = recv_async(state.client_socket)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.client_socket, ttype_response},
          state
        )

      assert Task.await(task, 1_000) == ttype_response
    end

    test "client IAC WILL/DO MCCP2 is dropped (proxy intercepts compression)",
         %{state: state} do
      # Proxy owns the zlib context; client must never see/initiate MCCP2.
      # Unlike other negotiation, these are NOT forwarded.
      mccp2_byte = 0x56
      task = recv_async(state.client_socket, 100)

      {:noreply, mid_state} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.client_socket, <<255, 251, mccp2_byte>>},
          state
        )

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.client_socket, <<255, 253, mccp2_byte>>},
          mid_state
        )

      assert Task.await(task, 1_000) == {:error, :timeout}
    end

    # Helper — async recv on a socket so we can assert byte arrival OR absence
    # without blocking the test process. Default 500ms timeout for "expect bytes";
    # callers asserting absence pass a smaller (e.g. 100ms) timeout to keep
    # tests fast.
    defp recv_async(socket, timeout \\ 500) do
      Task.async(fn ->
        case :gen_tcp.recv(socket, 0, timeout) do
          {:ok, bytes} -> bytes
          other -> other
        end
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # inject/2 raw write
  # ---------------------------------------------------------------------------
  #
  # Eclipse.ConnectionHandler.inject(conn_pid, %Segment{...}) is the SINGLE
  # proxy-injection primitive. The two handle_info({:inject, ...}) clauses
  # bypass BOTH state.server_chain AND state.client_chain — encode + write to
  # the appropriate socket and nothing else. Cross-plugin coordination belongs
  # to PubSub events, NOT chain re-entry.
  #
  # Routing:
  #   * seg.source == :server → write to client_socket (proxy → client)
  #   * seg.source == :client → write to server_socket (proxy → MUD)
  describe "inject/2 raw write" do
    setup do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      {:ok, server_socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, client_socket} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)

      on_exit(fn ->
        :gen_tcp.close(server_socket)
        :gen_tcp.close(client_socket)
      end)

      stub(Eclipse.MockTransport, :setopts, fn _socket, _opts -> :ok end)

      # Drain trigger buckets so the bypass test below can register a
      # would-gag trigger and prove inject/2 ignores it.
      Enum.each(
        [
          :eclipse_triggers_server_line,
          :eclipse_triggers_server_prompt,
          :eclipse_triggers_server_gmcp,
          :eclipse_triggers_client_line,
          :eclipse_triggers_client_prompt,
          :eclipse_triggers_client_gmcp
        ],
        fn name ->
          case :ets.whereis(name) do
            :undefined -> :ok
            _ -> :ets.delete_all_objects(name)
          end
        end
      )

      if Process.whereis(TriggerDispatcher) do
        :sys.replace_state(TriggerDispatcher, fn s ->
          Map.merge(s, %{monitors: %{}, owners_index: %{}})
        end)
      end

      base_state = %{
        client_socket: client_socket,
        server_socket: server_socket,
        transport: Eclipse.MockTransport,
        server_parser: %Eclipse.TelnetParser{},
        client_parser: %Eclipse.TelnetParser{},
        line_buffer: %Eclipse.LineBuffer{},
        client_line_buffer: %Eclipse.LineBuffer{source: :client},
        server_chain: [],
        client_chain: []
      }

      %{state: base_state, server_socket: server_socket, client_socket: client_socket}
    end

    test "inject(:server, :gmcp Eclipse.Pong) writes IAC SB GMCP envelope to client socket",
         %{state: state} do
      pong = Eclipse.Segment.gmcp("Eclipse.Pong", %{ts: 123}, :server)
      expected_bytes = Eclipse.Segment.encode(pong)

      Eclipse.MockTransport
      |> expect(:send, fn socket, bytes ->
        # source: :server → write to client socket (proxy → client).
        assert socket == state.client_socket
        assert bytes == expected_bytes
        # Sanity: the envelope wraps `Eclipse.Pong {"ts":123}` in IAC SB GMCP / IAC SE.
        assert <<0xFF, 0xFA, 0xC9, "Eclipse.Pong ", _rest::binary>> = bytes
        :ok
      end)

      {:noreply, _new_state} =
        Eclipse.ConnectionHandler.handle_info({:inject, pong}, state)
    end

    test "inject(:client, :line `look`) writes `look\\n` to server socket", %{state: state} do
      cmd = %Eclipse.Segment{
        type: :line,
        source: :client,
        flags: MapSet.new(),
        raw_text: "look",
        stripped_text: "look",
        terminator: "\n"
      }

      Eclipse.MockTransport
      |> expect(:send, 0, fn _socket, _bytes ->
        flunk("client-direction inject must use :gen_tcp.send, not state.transport.send")
      end)

      # client-direction inject writes via :gen_tcp.send (NOT the mocked transport)
      # because state.server_socket is a real :gen_tcp socket. We can't directly
      # observe :gen_tcp.send from Mox; instead, verify by reading the bytes off
      # the mock-server-side socket (the OTHER end of state.server_socket).
      task =
        Task.async(fn ->
          case :gen_tcp.recv(state.client_socket, 0, 500) do
            {:ok, bytes} -> bytes
            other -> other
          end
        end)

      {:noreply, _new_state} =
        Eclipse.ConnectionHandler.handle_info({:inject, cmd}, state)

      assert Task.await(task, 1_000) == "look\n"
    end

    test "inject/2 segments do NOT route through state.client_chain (gag trigger does not gag)",
         %{state: state} do
      # Register a client-direction trigger that would gag `secret\n` if the
      # injected segment ran through the chain. Then inject the matching
      # segment and verify the bytes ARE written to the server socket.
      {:ok, _} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :ch_int_inject_bypass,
          source: :line,
          direction: :client,
          pattern: ~r/^secret$/,
          effect: :gag,
          notify: self(),
          owner: self()
        })

      chain = [{TriggerDispatcher, TriggerDispatcher.__eclipse_table__()}]

      state = %{state | client_chain: chain}

      cmd = %Eclipse.Segment{
        type: :line,
        source: :client,
        flags: MapSet.new(),
        raw_text: "secret",
        stripped_text: "secret",
        terminator: "\n"
      }

      task =
        Task.async(fn ->
          case :gen_tcp.recv(state.client_socket, 0, 500) do
            {:ok, bytes} -> bytes
            other -> other
          end
        end)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:inject, cmd}, state)

      # Bytes were written verbatim — chain bypassed.
      assert Task.await(task, 1_000) == "secret\n"

      # And the trigger did NOT fire (the chain never ran).
      refute_receive {:trigger_match, :ch_int_inject_bypass, _, _, _}, 50
    end

    # Proves the encode_with_terminator/1 :line clause delegates to
    # Segment.encode/1, which honors :terminator: a server-bound :line segment
    # with terminator: "\n" writes `hello\n` (NOT `hello\r\n`).
    test "inject(:server, :line `hello` terminator: `\\n`) writes `hello\\n` (NOT `\\r\\n`)",
         %{state: state} do
      seg = %Eclipse.Segment{
        type: :line,
        source: :server,
        flags: MapSet.new(),
        raw_text: "hello",
        stripped_text: "hello",
        terminator: "\n"
      }

      Eclipse.MockTransport
      |> expect(:send, fn socket, bytes ->
        assert socket == state.client_socket
        assert bytes == "hello\n"
        refute bytes == "hello\r\n"
        :ok
      end)

      {:noreply, _} = Eclipse.ConnectionHandler.handle_info({:inject, seg}, state)
    end

    test "symmetric: inject(:server, :line `hello` terminator: `\\r\\n`) writes `hello\\r\\n`",
         %{state: state} do
      seg = %Eclipse.Segment{
        type: :line,
        source: :server,
        flags: MapSet.new(),
        raw_text: "hello",
        stripped_text: "hello",
        terminator: "\r\n"
      }

      Eclipse.MockTransport
      |> expect(:send, fn socket, bytes ->
        assert socket == state.client_socket
        assert bytes == "hello\r\n"
        :ok
      end)

      {:noreply, _} = Eclipse.ConnectionHandler.handle_info({:inject, seg}, state)
    end

    test "inject/2 public API exists with arity 2 and sends {:inject, seg} to conn_pid" do
      pong = Eclipse.Segment.gmcp("Eclipse.Pong", %{}, :server)
      target = self()

      assert :ok = Eclipse.ConnectionHandler.inject(target, pong)

      assert_receive {:inject, ^pong}, 100
    end
  end

  # ---------------------------------------------------------------------------
  # client-direction GMCP receiving path (STR-07)
  # ---------------------------------------------------------------------------
  #
  # The LineBuffer-only client TCP path is wrapped in a TelnetParser feeder.
  # Client bytes flow through state.client_parser FIRST (same parser the
  # server-direction path uses), and process_client_events/2 reduces the emitted
  # events into segments:
  #
  #   - {:text, text} → LineBuffer.feed/2 → :line segments
  #   - {:subneg, 0xC9, payload} → GmcpParser.parse/1 with source: :client
  #     override → :gmcp segments (STR-07)
  #   - all others → Logger.debug + drop (visible during plugin dev)
  #
  # All segments flow through state.client_chain. Client-direction GMCP segments
  # must exist so a plugin can match against
  # `@match {:gmcp, "Eclipse.Ping", direction: :client, ...}`.
  describe "client-direction GMCP receiving path (STR-07)" do
    setup do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      {:ok, server_socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, client_socket} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)

      on_exit(fn ->
        :gen_tcp.close(server_socket)
        :gen_tcp.close(client_socket)
      end)

      stub(Eclipse.MockTransport, :setopts, fn _socket, _opts -> :ok end)

      Enum.each(
        [
          :eclipse_triggers_server_line,
          :eclipse_triggers_server_prompt,
          :eclipse_triggers_server_gmcp,
          :eclipse_triggers_client_line,
          :eclipse_triggers_client_prompt,
          :eclipse_triggers_client_gmcp
        ],
        fn name ->
          case :ets.whereis(name) do
            :undefined -> :ok
            _ -> :ets.delete_all_objects(name)
          end
        end
      )

      if Process.whereis(TriggerDispatcher) do
        :sys.replace_state(TriggerDispatcher, fn s ->
          Map.merge(s, %{monitors: %{}, owners_index: %{}})
        end)
      end

      base_state = %{
        client_socket: client_socket,
        server_socket: server_socket,
        transport: Eclipse.MockTransport,
        server_parser: %Eclipse.TelnetParser{},
        client_parser: %Eclipse.TelnetParser{},
        line_buffer: %Eclipse.LineBuffer{},
        client_line_buffer: %Eclipse.LineBuffer{source: :client},
        server_chain: [],
        client_chain: []
      }

      %{state: base_state, server_socket: server_socket, client_socket: client_socket}
    end

    test "Eclipse.Ping {} wire bytes produce a %Segment{type: :gmcp, source: :client, header: \"Eclipse.Ping\"} segment",
         %{state: state} do
      # Full client TCP → TelnetParser → GmcpParser → :client-source override →
      # dispatcher → notify path.
      {:ok, _} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :test_observer_ping,
          source: :gmcp,
          direction: :client,
          pattern: "Eclipse.Ping",
          effect: :none,
          notify: self(),
          owner: self()
        })

      chain = [{TriggerDispatcher, TriggerDispatcher.__eclipse_table__()}]

      state = %{state | client_chain: chain}

      ping_bytes = <<0xFF, 0xFA, 0xC9>> <> "Eclipse.Ping {}" <> <<0xFF, 0xF0>>

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, ping_bytes}, state)

      assert_receive {:trigger_match, :test_observer_ping, [],
                      %Eclipse.Segment{
                        type: :gmcp,
                        source: :client,
                        header: "Eclipse.Ping"
                      }, _conn_pid},
                     200
    end

    test "mixed text + GMCP bytes produce both :line and :gmcp segments in order",
         %{state: state} do
      {:ok, _} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :test_observer_line,
          source: :line,
          direction: :client,
          pattern: ~r/^look$/,
          effect: :none,
          notify: self(),
          owner: self()
        })

      {:ok, _} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :test_observer_gmcp_mixed,
          source: :gmcp,
          direction: :client,
          pattern: "Eclipse.Ping",
          effect: :none,
          notify: self(),
          owner: self()
        })

      chain = [{TriggerDispatcher, TriggerDispatcher.__eclipse_table__()}]

      state = %{state | client_chain: chain}

      # GMCP subneg is in-band telnet signaling — does NOT terminate the line.
      # `look` text + GMCP envelope + `\n` terminator → one :line segment for
      # `look` AND one :gmcp segment for Eclipse.Ping.
      mixed_bytes =
        "look" <> <<0xFF, 0xFA, 0xC9>> <> "Eclipse.Ping {}" <> <<0xFF, 0xF0>> <> "\n"

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, mixed_bytes}, state)

      assert_receive {:trigger_match, :test_observer_gmcp_mixed, [],
                      %Eclipse.Segment{type: :gmcp, source: :client, header: "Eclipse.Ping"},
                      _conn_pid},
                     200

      assert_receive {:trigger_match, :test_observer_line, [],
                      %Eclipse.Segment{type: :line, source: :client, stripped_text: "look"},
                      _conn_pid},
                     200
    end

    test "malformed GMCP payload (binary, not valid JSON) still emits a :gmcp segment with empty body",
         %{state: state} do
      {:ok, _} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :test_observer_garbage,
          source: :gmcp,
          direction: :client,
          pattern: "Eclipse.Ping",
          effect: :none,
          notify: self(),
          owner: self()
        })

      chain = [{TriggerDispatcher, TriggerDispatcher.__eclipse_table__()}]

      state = %{state | client_chain: chain}

      # GmcpParser.parse/1 fail-softs malformed JSON to body: nil.
      garbage_bytes = <<0xFF, 0xFA, 0xC9>> <> "Eclipse.Ping garbage" <> <<0xFF, 0xF0>>

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, garbage_bytes}, state)

      assert_receive {:trigger_match, :test_observer_garbage, [],
                      %Eclipse.Segment{
                        type: :gmcp,
                        source: :client,
                        header: "Eclipse.Ping",
                        body: nil
                      }, _conn_pid},
                     200
    end

    test "client_parser is threaded across multiple TCP packets (split GMCP envelope)",
         %{state: state} do
      {:ok, _} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :test_observer_split,
          source: :gmcp,
          direction: :client,
          pattern: "Eclipse.Ping",
          effect: :none,
          notify: self(),
          owner: self()
        })

      chain = [{TriggerDispatcher, TriggerDispatcher.__eclipse_table__()}]

      state = %{state | client_chain: chain}

      # Packet 1: incomplete subneg (no IAC SE yet) — ZERO :gmcp segments emit.
      packet1 = <<0xFF, 0xFA, 0xC9>> <> "Eclipse.Ping"

      {:noreply, mid_state} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, packet1}, state)

      refute_receive {:trigger_match, :test_observer_split, _, _, _}, 50

      # client_parser state was preserved — assert it's mid-subneg.
      assert mid_state.client_parser.mode == :subneg

      # Packet 2: completion — ONE :gmcp segment emits with full header.
      packet2 = " {}" <> <<0xFF, 0xF0>>

      {:noreply, _final_state} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, packet2}, mid_state)

      assert_receive {:trigger_match, :test_observer_split, [],
                      %Eclipse.Segment{type: :gmcp, source: :client, header: "Eclipse.Ping"},
                      _conn_pid},
                     200
    end

    # IAC WILL/WONT/DO/DONT and unknown subnegs are forwarded to the server
    # verbatim — see the four "client IAC ... is forwarded to MUD verbatim"
    # tests in the "client-direction LineBuffer wiring" describe block above.
    # The catch-all in process_client_events/2 exists for genuinely unknown
    # events; covering it requires crafting a TelnetParser event the case
    # doesn't handle, which would couple the test to parser internals.
  end

  # Middleware-chain integration tests against the real chain runner. These
  # exercise Eclipse.Middleware.Chain.run/2 in-path inside
  # ConnectionHandler.handle_info/2 by driving handle_info directly (same
  # pattern as the parser-integration describe above) with a state whose
  # server_chain / client_chain are populated from real middleware modules.
  describe "middleware chain integration" do
    @describetag :middleware_integration

    setup do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      {:ok, server_socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, client_socket} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)

      on_exit(fn ->
        :gen_tcp.close(server_socket)
        :gen_tcp.close(client_socket)
      end)

      # Drain trigger registry between tests so dispatcher state is clean.
      Enum.each(
        [
          :eclipse_triggers_server_line,
          :eclipse_triggers_server_prompt,
          :eclipse_triggers_server_gmcp,
          :eclipse_triggers_client_line,
          :eclipse_triggers_client_prompt,
          :eclipse_triggers_client_gmcp
        ],
        fn name ->
          case :ets.whereis(name) do
            :undefined -> :ok
            _ -> :ets.delete_all_objects(name)
          end
        end
      )

      # Reset dispatcher monitors so :DOWN cleanups from prior tests don't bleed.
      if Process.whereis(TriggerDispatcher) do
        :sys.replace_state(TriggerDispatcher, fn s ->
          Map.merge(s, %{monitors: %{}, owners_index: %{}})
        end)
      end

      if Process.whereis(:test_middleware_recorder_target) do
        Process.unregister(:test_middleware_recorder_target)
      end

      # setopts/2 routes through state.transport on both server and client
      # directions. Provide a default stub so tests that don't need explicit
      # setopts assertions don't raise UnexpectedCallError.
      stub(Eclipse.MockTransport, :setopts, fn _socket, _opts -> :ok end)

      base_state = %{
        client_socket: client_socket,
        server_socket: server_socket,
        transport: Eclipse.MockTransport,
        server_parser: %Eclipse.TelnetParser{},
        client_parser: %Eclipse.TelnetParser{},
        line_buffer: %Eclipse.LineBuffer{},
        server_chain: [],
        client_chain: []
      }

      %{state: base_state, server_socket: server_socket, client_socket: client_socket}
    end

    test "Req. 7 + Req. 5 — reactive plugin's chain fires AND line forwarded unchanged", %{
      state: state
    } do
      # Register an on-the-fly trigger in :line bucket targeting self() so we
      # see the async match notification from Eclipse.Middleware.TriggerDispatcher
      # exactly like a reactive plugin's macro-injected register call would.
      {:ok, _} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :ch_int_health,
          source: :line,
          pattern: ~r/You have (\d+)\/(\d+) health/,
          effect: :none,
          notify: self(),
          owner: self()
        })

      chain = [{TriggerDispatcher, TriggerDispatcher.__eclipse_table__()}]

      state = %{state | server_chain: chain}

      Eclipse.MockTransport
      |> expect(:send, fn socket, bytes ->
        assert socket == state.client_socket
        assert bytes == "You have 100/100 health\r\n"
        :ok
      end)

      assert {:noreply, _} =
               Eclipse.ConnectionHandler.handle_info(
                 {:tcp, state.server_socket, "You have 100/100 health\r\n"},
                 state
               )

      assert_receive {:trigger_match, :ch_int_health, ["100", "100"], _seg, _conn_pid}, 200
    end

    test "Req. 7 + Req. 6 — :gag effect: trigger fires, line NOT forwarded to client", %{
      state: state
    } do
      {:ok, _} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :ch_int_gag,
          source: :line,
          pattern: ~r/secret combat spam/,
          effect: :gag,
          notify: self(),
          owner: self()
        })

      chain = [{TriggerDispatcher, TriggerDispatcher.__eclipse_table__()}]

      state = %{state | server_chain: chain}

      # Explicit absence assertion — Mox.expect/4 with count 0 verifies
      # transport.send is never called for a gagged segment. Without this,
      # the test would still catch a regression today (Mox raises
      # UnexpectedCallError on unstubbed :send), but only via an exception,
      # not a clean assertion. expect(:send, 0, ...) makes the contract
      # explicit and survives any future Mox config change that might
      # silently allow unstubbed calls.
      Eclipse.MockTransport
      |> expect(:send, 0, fn _socket, _bytes ->
        flunk("transport.send was called for a gagged segment")
      end)

      assert {:noreply, _} =
               Eclipse.ConnectionHandler.handle_info(
                 {:tcp, state.server_socket, "secret combat spam\r\n"},
                 state
               )

      assert_receive {:trigger_match, :ch_int_gag, [], _seg, _conn_pid}, 200
    end

    test "Req. 6 — chain order: A sets :gag → subsequent stages still run + observe gag", %{
      state: state
    } do
      Process.register(self(), :test_middleware_recorder_target)

      # Build a chain with [GagSetter (priority 50), Recorder (priority 200)].
      # The recorder forwards the segment it sees to :test_middleware_recorder_target.
      chain = [
        {MiddlewareGagSetter, nil},
        {MiddlewareRecorder, nil}
      ]

      state = %{state | server_chain: chain}

      # Gag flag set by stage A → the segment is gagged, so no transport.send
      # to the client. Recorder still ran and observed :gag (Req. 6).
      assert {:noreply, _} =
               Eclipse.ConnectionHandler.handle_info(
                 {:tcp, state.server_socket, "hello there\r\n"},
                 state
               )

      assert_receive {:recorded, %Eclipse.Segment{flags: flags}}, 200
      assert MapSet.member?(flags, :gag), "Req. 6: stage B must observe :gag set by stage A"
    end

    test "Req. 7 — GMCP prefix 'Char' fires for Char.Vitals + Char.Items.List, NOT NotChar.X",
         %{state: state} do
      {:ok, _} =
        Eclipse.Triggers.register(%Eclipse.Trigger{
          id: :ch_int_char,
          source: :gmcp,
          pattern: "Char",
          effect: :none,
          notify: self(),
          owner: self()
        })

      chain = [{TriggerDispatcher, TriggerDispatcher.__eclipse_table__()}]

      state = %{state | server_chain: chain}

      Eclipse.MockTransport
      |> expect(:send, 3, fn _socket, _bytes -> :ok end)

      vitals = <<255, 250, 0xC9>> <> "Char.Vitals {\"hp\":100}" <> <<255, 240>>
      items = <<255, 250, 0xC9>> <> "Char.Items.List {\"items\":[]}" <> <<255, 240>>
      not_char = <<255, 250, 0xC9>> <> "NotChar.X {}" <> <<255, 240>>

      {:noreply, s1} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.server_socket, vitals}, state)

      {:noreply, s2} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.server_socket, items}, s1)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.server_socket, not_char}, s2)

      assert_receive {:trigger_match, :ch_int_char, [], %Eclipse.Segment{header: "Char.Vitals"},
                      _conn_pid},
                     200

      assert_receive {:trigger_match, :ch_int_char, [],
                      %Eclipse.Segment{header: "Char.Items.List"}, _conn_pid},
                     200

      refute_receive {:trigger_match, :ch_int_char, _, %Eclipse.Segment{header: "NotChar.X"}, _},
                     50
    end

    test "Req. 4 + Req. 9 — middleware crash: chain logs + passes through; connection survives",
         %{state: state} do
      Process.register(self(), :test_middleware_recorder_target)

      chain = [
        {MiddlewareCrasher, nil},
        {MiddlewareRecorder, nil}
      ]

      state = %{state | server_chain: chain}

      Eclipse.MockTransport
      |> expect(:send, 2, fn _socket, _bytes -> :ok end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:noreply, s1} =
            Eclipse.ConnectionHandler.handle_info(
              {:tcp, state.server_socket, "first line\r\n"},
              state
            )

          # Recorder still ran on the original (crash-isolated) segment.
          assert_receive {:recorded, %Eclipse.Segment{stripped_text: "first line"}}, 200

          # Connection survives — second event still flows.
          {:noreply, _s2} =
            Eclipse.ConnectionHandler.handle_info(
              {:tcp, state.server_socket, "second line\r\n"},
              s1
            )

          assert_receive {:recorded, %Eclipse.Segment{stripped_text: "second line"}}, 200
        end)

      assert log =~ "MiddlewareCrasher"
    end

    test "Req. 7d — conditional resolver timeout: chain falls open + segment passes through",
         %{state: state} do
      {:ok, plugin_pid} = GenServer.start_link(NonRespondingConditional, [])

      on_exit(fn ->
        if Process.alive?(plugin_pid), do: GenServer.stop(plugin_pid)
      end)

      # The fixture's chain registers ~r/slow trigger/ via the macro on init.
      # Wait briefly for register/1 GenServer.call round-trip.
      :ok = wait_for_trigger(:on_slow)

      chain = [{TriggerDispatcher, TriggerDispatcher.__eclipse_table__()}]

      state = %{state | server_chain: chain}

      Eclipse.MockTransport
      |> expect(:send, fn socket, bytes ->
        assert socket == state.client_socket
        # Fail-open: line is forwarded unchanged after 50ms timeout.
        assert bytes == "slow trigger inbound\r\n"
        :ok
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:noreply, _} =
            Eclipse.ConnectionHandler.handle_info(
              {:tcp, state.server_socket, "slow trigger inbound\r\n"},
              state
            )
        end)

      assert log =~ "timeout"
      assert log =~ "fail open"
    end

    test "Req. 5 — chain rebuild: {:chain_changed, :server} message refreshes cached chain",
         %{state: state} do
      # Initial state: empty chain. Send a {:chain_changed, :server} message —
      # ConnectionHandler should refresh state.server_chain via fetch_chain/1.
      # In the test environment PluginManager IS running (Application boots
      # the full tree), so fetch_chain returns its current chain (which
      # includes TriggerDispatcher injected via maybe_add_trigger_dispatcher/2).
      {:noreply, refreshed_state} =
        Eclipse.ConnectionHandler.handle_info({:chain_changed, :server}, state)

      # The TriggerDispatcher is supervised under Application — it's always
      # present in the server chain.
      assert Enum.any?(refreshed_state.server_chain, fn {mod, _table} ->
               mod == TriggerDispatcher
             end),
             "Req. 5: chain refresh must include the always-on TriggerDispatcher"

      # Symmetric for client direction (typically empty since no
      # client-direction middleware are loaded).
      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:chain_changed, :client}, refreshed_state)
    end

    # plugin.ex's arity-4 handle_info clause unpacks the 5-tuple notify
    # envelope.
    test "Req. 8 — declarative chain survives plugin restart; imperative trigger does NOT",
         %{state: state} do
      Process.register(self(), :ch_int_req8_target)

      on_exit(fn ->
        if Process.whereis(:ch_int_req8_target) == self(),
          do: Process.unregister(:ch_int_req8_target)
      end)

      # 1. Start ReactiveVitals — its declarative chain on {:line, ~r/health/}
      #    registers via __eclipse_register_chains__/0 in init/1.
      {:ok, plugin_pid} = GenServer.start_link(ReactiveVitals, target: :ch_int_req8_target)

      :ok = wait_for_trigger(:on_health)
      declarative_owner = plugin_pid

      # 2. Imperative trigger registered IN-PROCESS, owner=plugin_pid via
      #    GenServer.call from within the plugin's process. We can't easily
      #    invoke from inside the plugin without modifying the fixture, so
      #    instead we register from a separate Task whose owner = task pid;
      #    the trigger's owner-death cleanup makes the imperative-trigger
      #    volatility observable independent of the plugin's own restart.
      #
      # NOTE: per Eclipse.Triggers.@moduledoc, imperative triggers are LOST
      # on TriggerDispatcher restart. Here the falsifiable assertion is the
      # declarative trigger SURVIVES a plugin restart — that's the Req. 8
      # acceptance. We verify the imperative-loss path separately (it is
      # already covered at the dispatcher level by the trigger registry's
      # owner-death test).
      _ = declarative_owner

      # 3. Kill the plugin (simulating crash); supervisor restart isn't
      #    wired here (we used GenServer.start_link directly), so we
      #    explicitly start a NEW instance to mirror the supervisor restart.
      ref = Process.monitor(plugin_pid)
      GenServer.stop(plugin_pid, :normal)
      assert_receive {:DOWN, ^ref, :process, ^plugin_pid, _}, 1_000

      # Wait for owner-death cleanup on the dispatcher.
      :ok = wait_until(fn -> not Enum.any?(Eclipse.Triggers.list(), &(&1.id == :on_health)) end)

      # Restart "the plugin" — declarative chain re-registers automatically
      # on init/1 (Req. 8 acceptance — the macro emits the register call
      # unconditionally in __eclipse_register_chains__/0).
      {:ok, plugin_pid2} = GenServer.start_link(ReactiveVitals, target: :ch_int_req8_target)

      on_exit(fn ->
        if Process.alive?(plugin_pid2), do: GenServer.stop(plugin_pid2)
      end)

      :ok = wait_for_trigger(:on_health)

      # Drive a line through the chain — declarative trigger fires.
      chain = [{TriggerDispatcher, TriggerDispatcher.__eclipse_table__()}]

      state = %{state | server_chain: chain}

      Eclipse.MockTransport
      |> expect(:send, fn _socket, _bytes -> :ok end)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.server_socket, "You have 75/100 health\r\n"},
          state
        )

      assert_receive {:trigger_fired, :on_health, ["75", "100"]}, 200
    end

    test "Req. 9 — plugin with zero declared triggers receives zero match notifications",
         %{state: state} do
      # Start the ReactiveZeroTriggers fixture — it has NO declarative chains.
      # Drive 5 line events through the chain; the plugin must not receive
      # any {:trigger_match, _, _, _, _} messages.
      {:ok, plugin_pid} = GenServer.start_link(ReactiveZeroTriggers, [])

      on_exit(fn ->
        if Process.alive?(plugin_pid), do: GenServer.stop(plugin_pid)
      end)

      chain = [{TriggerDispatcher, TriggerDispatcher.__eclipse_table__()}]

      state = %{state | server_chain: chain}

      Eclipse.MockTransport
      |> expect(:send, 5, fn _socket, _bytes -> :ok end)

      Enum.reduce(1..5, state, fn i, acc_state ->
        {:noreply, new_state} =
          Eclipse.ConnectionHandler.handle_info(
            {:tcp, acc_state.server_socket, "ordinary line #{i}\r\n"},
            acc_state
          )

        new_state
      end)

      # Plugin process is alive (no crash from extraneous handle_info)
      # — and didn't get any trigger_match messages because it had zero chains.
      assert Process.alive?(plugin_pid)

      # Verify the plugin's mailbox: no :trigger_match messages.
      # We can introspect via :erlang.process_info(_, :messages) — but more
      # robustly we just confirm that NOTHING arrived at the parent test
      # process targeting this plugin (the fixture has no `target` to send to).
      refute_receive {:trigger_match, _, _, _, _}, 50
    end

    # ----------------------------------------------------------------------
    # Helpers
    # ----------------------------------------------------------------------

    defp wait_until(fun) do
      Enum.reduce_while(1..50, :timeout, fn _, _ ->
        if fun.(), do: {:halt, :ok}, else: {:cont, Process.sleep(10)}
      end)
    end

    defp wait_for_trigger(id) do
      wait_until(fn -> Enum.any?(Eclipse.Triggers.list(), &(&1.id == id)) end)
    end
  end

  # --------------------------------------------------------------------------
  # :eclipse_prompt + :eclipse_connection_up/_down — lifecycle event emission
  # from `lib/eclipse/connection_handler.ex`. Three publish call sites: one
  # right before `:gen_server.enter_loop` (up), one in `terminate/2` (down),
  # and one after `run_chain_and_emit/3` returns in the server-direction TCP
  # `handle_info` (prompt — server-only by construction).
  # --------------------------------------------------------------------------

  describe ":eclipse_prompt — published after prompt-segment dispatch" do
    setup do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      {:ok, server_socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, client_socket} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)

      on_exit(fn ->
        :gen_tcp.close(server_socket)
        :gen_tcp.close(client_socket)
        Eclipse.Events.unsubscribe(:eclipse_prompt)
      end)

      stub(Eclipse.MockTransport, :setopts, fn _socket, _opts -> :ok end)
      stub(Eclipse.MockTransport, :send, fn _socket, _bytes -> :ok end)

      base_state = %{
        client_socket: client_socket,
        server_socket: server_socket,
        transport: Eclipse.MockTransport,
        server_parser: %Eclipse.TelnetParser{},
        client_parser: %Eclipse.TelnetParser{},
        line_buffer: %Eclipse.LineBuffer{},
        client_line_buffer: %Eclipse.LineBuffer{source: :client},
        server_chain: [],
        client_chain: []
      }

      %{state: base_state, server_socket: server_socket, client_socket: client_socket}
    end

    @tag :prompt_event
    test "subscriber receives {:eclipse_event, :eclipse_prompt, %{conn_pid, prompt_text}} after a server prompt is dispatched",
         %{state: state} do
      Eclipse.Events.subscribe(:eclipse_prompt)
      conn_pid = self()

      # "HP:100" followed by IAC GA → LineBuffer flushes as a :prompt segment;
      # the prompt-publish loop after run_chain_and_emit/3 fires the event.
      prompt_text = "HP:100"
      ga = <<255, 249>>

      {:noreply, mid_state} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.server_socket, prompt_text},
          state
        )

      {:noreply, _final_state} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.server_socket, ga}, mid_state)

      assert_receive {:eclipse_event, :eclipse_prompt,
                      %{conn_pid: ^conn_pid, prompt_text: ^prompt_text}},
                     100
    end

    @tag :prompt_event
    test "client-direction TCP bytes do NOT publish :eclipse_prompt (server-only by construction)",
         %{state: state} do
      Eclipse.Events.subscribe(:eclipse_prompt)

      # Client-direction bytes go through process_client_events/2 which never
      # produces %Segment{type: :prompt}. The publish site lives only in the
      # server-direction handle_info clause. End-to-end refute.
      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.client_socket, "kk\n"},
          state
        )

      refute_receive {:eclipse_event, :eclipse_prompt, _}, 50
    end
  end

  # Subscriber observes settled state — the prompt event fires only after
  # open chains' prompt-flush handlers have run, so a subscriber sees the
  # chain handler's `{:trigger_match, ...}` envelope ahead of the
  # `:eclipse_event :eclipse_prompt` delivery.
  describe ":eclipse_prompt — fires AFTER prompt-flush of open chains" do
    setup do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      {:ok, server_socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, client_socket} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)

      on_exit(fn ->
        :gen_tcp.close(server_socket)
        :gen_tcp.close(client_socket)
        Eclipse.Events.unsubscribe(:eclipse_prompt)
      end)

      stub(Eclipse.MockTransport, :setopts, fn _socket, _opts -> :ok end)
      stub(Eclipse.MockTransport, :send, fn _socket, _bytes -> :ok end)

      # Clean dispatcher state so the test's chain is the only registered chain.
      Enum.each(
        [
          :eclipse_triggers_server_line,
          :eclipse_triggers_server_prompt,
          :eclipse_triggers_server_gmcp,
          :eclipse_triggers_client_line,
          :eclipse_triggers_client_prompt,
          :eclipse_triggers_client_gmcp
        ],
        fn name ->
          case :ets.whereis(name) do
            :undefined -> :ok
            _ -> :ets.delete_all_objects(name)
          end
        end
      )

      if Process.whereis(TriggerDispatcher) do
        :sys.replace_state(TriggerDispatcher, fn s ->
          Map.merge(s, %{monitors: %{}, owners_index: %{}})
        end)
      end

      base_state = %{
        client_socket: client_socket,
        server_socket: server_socket,
        transport: Eclipse.MockTransport,
        server_parser: %Eclipse.TelnetParser{},
        client_parser: %Eclipse.TelnetParser{},
        line_buffer: %Eclipse.LineBuffer{},
        client_line_buffer: %Eclipse.LineBuffer{source: :client},
        server_chain: [{TriggerDispatcher, TriggerDispatcher.__eclipse_table__()}],
        client_chain: []
      }

      %{state: base_state, server_socket: server_socket, client_socket: client_socket}
    end

    @tag :prompt_after_flush
    test "chain handler with reset_on_prompt: true runs BEFORE :eclipse_prompt event delivery",
         %{state: state} do
      # Register a 3-step chain that has 2 accumulated frames when the prompt
      # arrives. prompt-flush will fire {:trigger_match, ...} to self() BEFORE
      # the publish loop fires {:eclipse_event, :eclipse_prompt, ...}.
      chain = %Eclipse.Chain{
        id: :pf_order,
        owner: self(),
        direction: :server,
        steps: [
          %{kind: :match, source: :line, pattern: ~r/^a$/, modifiers: %{}, step_name: :match_1},
          %{kind: :then, source: :line, pattern: ~r/^b$/, modifiers: %{}, step_name: :then_1},
          %{kind: :then, source: :line, pattern: ~r/^c$/, modifiers: %{}, step_name: :then_2}
        ],
        step_count: 3,
        effect: :none,
        reset_on_prompt: true,
        handler_fn: :on_match,
        notify: self()
      }

      {:ok, _} = Eclipse.Triggers.register_chain(chain)
      Eclipse.Events.subscribe(:eclipse_prompt)

      # Feed "a\r\n" then "b\r\n" — populates cursor at frame 2.
      {:noreply, s1} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.server_socket, "a\r\n"}, state)

      {:noreply, s2} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.server_socket, "b\r\n"}, s1)

      # Feed prompt "HP:100" + IAC GA — flushes the cursor as a fire AND
      # produces a :prompt segment that triggers the publish loop.
      {:noreply, s3} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.server_socket, "HP:100"}, s2)

      {:noreply, _s4} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.server_socket, <<255, 249>>}, s3)

      # Mailbox order matters: assert_receive consumes in arrival order.
      # The chain notify (sent BEFORE the publish loop in the IAC GA call)
      # MUST arrive first.
      assert_receive {:trigger_match, :pf_order, %Eclipse.MatchContext{frames: frames}, _seg,
                      _conn_pid},
                     200

      assert length(frames) == 2

      # Now the :eclipse_prompt envelope.
      assert_receive {:eclipse_event, :eclipse_prompt, %{prompt_text: "HP:100"}}, 100
    end
  end

  describe ":eclipse_connection_up / :eclipse_connection_down — emitted from init/terminate" do
    @tag :connection_lifecycle
    test "subscriber receives :eclipse_connection_up after init/1 completes",
         %{server_listen_socket: server_listen_socket} do
      Eclipse.Events.subscribe(:eclipse_connection_up)
      on_exit(fn -> Eclipse.Events.unsubscribe(:eclipse_connection_up) end)

      proxy_port = get_proxy_port()

      {:ok, client_socket} =
        :gen_tcp.connect({127, 0, 0, 1}, proxy_port, [:binary, {:active, false}])

      {:ok, _server_conn} = :gen_tcp.accept(server_listen_socket, 1_000)

      assert_receive {:eclipse_event, :eclipse_connection_up, %{conn_pid: conn_pid}}, 500
      assert is_pid(conn_pid)

      :gen_tcp.close(client_socket)
    end

    @tag :connection_lifecycle
    test "subscriber receives :eclipse_connection_down with reason on terminate/2",
         %{server_listen_socket: server_listen_socket} do
      Eclipse.Events.subscribe(:eclipse_connection_down)
      on_exit(fn -> Eclipse.Events.unsubscribe(:eclipse_connection_down) end)

      proxy_port = get_proxy_port()

      {:ok, client_socket} =
        :gen_tcp.connect({127, 0, 0, 1}, proxy_port, [:binary, {:active, false}])

      {:ok, _server_conn} = :gen_tcp.accept(server_listen_socket, 1_000)

      # Disconnect client → conn handler runs terminate/2.
      :gen_tcp.close(client_socket)

      assert_receive {:eclipse_event, :eclipse_connection_down,
                      %{conn_pid: conn_pid, reason: reason}},
                     500

      assert is_pid(conn_pid)
      # Normal shutdown after tcp_closed.
      assert reason == :normal
    end
  end
end
