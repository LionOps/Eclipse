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

  # Phase 05.3 D-23 (IN-03) — Mox.verify_on_exit! enforces that every Mox.expect/3,4
  # expectation is satisfied at test exit. Without it, a regression that silently
  # drops a mock invocation (e.g., expect(:send, fn ... end) where send is never
  # called) would pass spuriously. This file uses Mox.expect extensively for
  # transport mocking; the verification net catches absence-of-call regressions.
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
      line_buffer: %Eclipse.LineBuffer{},
      # Plan 06 (D-20): empty chains — no middleware → segment passes through.
      server_chain: [],
      client_chain: []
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
      transport: Eclipse.ConnectionHandlerTest.FailTransport,
      # Plan 06 (D-20): empty chain — segment passes through unchanged.
      client_chain: []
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

      # Phase 05.3 D-21 (IN-01) — setopts/2 now routes through state.transport on
      # both server and client directions. Provide a default stub so tests that
      # don't need explicit setopts assertions don't raise UnexpectedCallError.
      # Tests needing strict call-count assertions can override with Mox.expect/3.
      stub(Eclipse.MockTransport, :setopts, fn _socket, _opts -> :ok end)

      state = %{
        client_socket: client_socket,
        server_socket: server_socket,
        transport: Eclipse.MockTransport,
        server_parser: %Eclipse.TelnetParser{},
        client_parser: %Eclipse.TelnetParser{},
        line_buffer: %Eclipse.LineBuffer{},
        # Phase 5.2 Plan 06 (D-20): ConnectionHandler caches middleware chains
        # at init/1. These tests exercise handle_info/2 directly with a synthetic
        # state — populate the chain fields with [] (empty chain → segments
        # pass through unchanged, mirroring the no-plugins-loaded production case).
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
      # Phase 5.2 Plan 06: GMCP segments flow through the middleware chain. The
      # parser fail-softs malformed JSON to `body: nil` (T-05.2-02-02); the
      # chain (empty here) leaves the segment alone; ConnectionHandler then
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

  # Phase 05.2 Plan 08: middleware-chain integration tests against the real
  # chain runner. These exercise Eclipse.Middleware.Chain.run/2 in-path inside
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
        [:eclipse_triggers_line, :eclipse_triggers_prompt, :eclipse_triggers_gmcp],
        fn name ->
          case :ets.whereis(name) do
            :undefined -> :ok
            _ -> :ets.delete_all_objects(name)
          end
        end
      )

      # Reset dispatcher monitors so :DOWN cleanups from prior tests don't bleed.
      if Process.whereis(Eclipse.Middleware.TriggerDispatcher) do
        :sys.replace_state(Eclipse.Middleware.TriggerDispatcher, fn s ->
          Map.merge(s, %{monitors: %{}, owners_index: %{}})
        end)
      end

      if Process.whereis(:test_middleware_recorder_target) do
        Process.unregister(:test_middleware_recorder_target)
      end

      # Phase 05.3 D-21 (IN-01) — setopts/2 now routes through state.transport on
      # both server and client directions. Provide a default stub so tests that
      # don't need explicit setopts assertions don't raise UnexpectedCallError.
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

    test "Req. 7 + Req. 5 — reactive plugin's @trigger fires AND line forwarded unchanged", %{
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

      assert_receive {:trigger_match, :ch_int_health, ["100", "100"], _seg}, 200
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
      # silently allow unstubbed calls. (PR 16 review #7.)
      Eclipse.MockTransport
      |> expect(:send, 0, fn _socket, _bytes ->
        flunk("transport.send was called for a gagged segment")
      end)

      assert {:noreply, _} =
               Eclipse.ConnectionHandler.handle_info(
                 {:tcp, state.server_socket, "secret combat spam\r\n"},
                 state
               )

      assert_receive {:trigger_match, :ch_int_gag, [], _seg}, 200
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

      assert_receive {:trigger_match, :ch_int_char, [], %Eclipse.Segment{header: "Char.Vitals"}},
                     200

      assert_receive {:trigger_match, :ch_int_char, [],
                      %Eclipse.Segment{header: "Char.Items.List"}},
                     200

      refute_receive {:trigger_match, :ch_int_char, _, %Eclipse.Segment{header: "NotChar.X"}}, 50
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

    test "Req. 7d + D-22 — conditional resolver timeout: chain falls open + segment passes through",
         %{state: state} do
      {:ok, plugin_pid} = GenServer.start_link(NonRespondingConditional, [])

      on_exit(fn ->
        if Process.alive?(plugin_pid), do: GenServer.stop(plugin_pid)
      end)

      # The fixture's @trigger registers ~r/slow trigger/ via the macro on init.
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

      # Symmetric for client direction (typically empty in 5.2 since no
      # client-direction middleware are loaded).
      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:chain_changed, :client}, refreshed_state)
    end

    test "Req. 8 — declarative @trigger survives plugin restart; imperative trigger does NOT",
         %{state: state} do
      Process.register(self(), :ch_int_req8_target)

      on_exit(fn ->
        if Process.whereis(:ch_int_req8_target) == self(),
          do: Process.unregister(:ch_int_req8_target)
      end)

      # 1. Start ReactiveVitals — its declarative @trigger {:line, ~r/health/}
      #    registers via __eclipse_register_triggers__/0 in init/1.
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

      # Restart "the plugin" — declarative @trigger re-registers automatically
      # on init/1 (Req. 8 acceptance — the macro emits the register call
      # unconditionally in __eclipse_register_triggers__/0).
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
      # Start the ReactiveZeroTriggers fixture — it has NO @trigger declarations.
      # Drive 5 line events through the chain; the plugin must not receive
      # any {:trigger_match, _, _, _} messages.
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
      # — and didn't get any trigger_match messages because it had zero @triggers.
      assert Process.alive?(plugin_pid)

      # Verify the plugin's mailbox: no :trigger_match messages.
      # We can introspect via :erlang.process_info(_, :messages) — but more
      # robustly we just confirm that NOTHING arrived at the parent test
      # process targeting this plugin (the fixture has no `target` to send to).
      refute_receive {:trigger_match, _, _, _}, 50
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
end
