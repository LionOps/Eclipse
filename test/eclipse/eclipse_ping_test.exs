# Phase 6 STR-07 Req. 8 acceptance — Eclipse.Ping → Eclipse.Pong round-trip.
# Wave 0 RED scaffold un-skipped by Plan 07. Each test exercises the full
# bidirectional pipeline:
#
#   client TCP `Eclipse.Ping {}` wire bytes
#     → state.client_parser (Eclipse.TelnetParser feed)        [Plan 06 Task 2]
#     → process_client_events/2 :subneg @gmcp arm              [Plan 06 Task 2]
#     → Eclipse.GmcpParser.parse + source: :client override    [Plan 06 Task 2]
#     → state.client_chain (TriggerDispatcher bidirectional)   [Plan 04A]
#     → oc_match {:gmcp, "Eclipse.Ping"}, :client, :gag        [Plan 05]
#     → 5-tuple notify {:trigger_match, :on_ping, ctx, seg, conn_pid} [Plan 04B]
#     → Eclipse.Plugins.Ping.on_ping/4 (arity-4 dispatch)      [Plan 05 + 07]
#     → Eclipse.ConnectionHandler.inject(conn_pid, pong)        [Plan 06 Task 1]
#     → handle_info({:inject, %Segment{source: :server} = pong}, state)
#     → encode_with_terminator → state.transport.send(client_socket, bytes)
#
# Negative assertion: the Ping bytes must NOT reach the server socket
# (the `:gag` positional flag on the client-direction match takes effect
# at the proxy→server boundary).
defmodule Eclipse.EclipsePingTest do
  use ExUnit.Case, async: false

  import Mox

  alias Eclipse.Middleware.TriggerDispatcher

  setup :verify_on_exit!

  @moduletag :integration

  setup do
    # Real :gen_tcp loopback pair for state.server_socket — the client TCP path
    # uses :gen_tcp.send (NOT state.transport.send) for forwarding to the MUD,
    # so we observe absence-of-bytes via :gen_tcp.recv on the OTHER end.
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listener)
    {:ok, server_socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, mud_peer_socket} = :gen_tcp.accept(listener, 1_000)
    :gen_tcp.close(listener)

    # Mox stub for state.transport.send (used by inject/2 :server-source clause
    # for the client-bound Pong write).
    stub(Eclipse.MockTransport, :setopts, fn _socket, _opts -> :ok end)

    # Drain trigger buckets so prior tests don't leak chain registrations into
    # the client_gmcp bucket where Ping's match decorator lives.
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

      # HI-02 — chain skeletons are in ETS now, not GS state.
      case :ets.whereis(:eclipse_chain_skeletons) do
        :undefined -> :ok
        _ -> :ets.delete_all_objects(:eclipse_chain_skeletons)
      end
    end

    # Start Eclipse.Plugins.Ping under PluginSupervisor synchronously so its
    # oc_match decorator registers BEFORE the test fires bytes through the
    # chain. The Application autoload prefix (D-12) loads Ping at boot, but
    # the setup above wipes the chain skeletons + drains the buckets — so we
    # start a fresh Ping instance here and let init/1 →
    # __eclipse_register_chains__/0 re-register the oc_match decorator in
    # the now-empty buckets.
    ping_pid =
      case Eclipse.PluginSupervisor.start_plugin(Eclipse.Plugins.Ping, []) do
        {:ok, pid} ->
          pid

        {:error, {:already_started, _pid}} ->
          # Already running from autoload — restart it so its register_chain/1
          # call lands in the freshly-cleared client_gmcp bucket.
          :ok = Eclipse.PluginSupervisor.stop_plugin(Eclipse.Plugins.Ping)
          {:ok, fresh_pid} = Eclipse.PluginSupervisor.start_plugin(Eclipse.Plugins.Ping, [])
          fresh_pid
      end

    on_exit(fn ->
      if Process.alive?(ping_pid) do
        _ = Eclipse.PluginSupervisor.stop_plugin(Eclipse.Plugins.Ping)
      end

      :gen_tcp.close(server_socket)
      :gen_tcp.close(mud_peer_socket)
    end)

    chain = [{TriggerDispatcher, TriggerDispatcher.__eclipse_table__()}]

    state = %{
      # MockTransport for client-bound writes (Pong arrives here).
      client_socket: make_ref(),
      # Real loopback pair for server-bound writes — recv on mud_peer_socket
      # tells us whether Ping leaked through.
      server_socket: server_socket,
      transport: Eclipse.MockTransport,
      server_parser: %Eclipse.TelnetParser{},
      client_parser: %Eclipse.TelnetParser{},
      line_buffer: %Eclipse.LineBuffer{},
      client_line_buffer: %Eclipse.LineBuffer{source: :client},
      server_chain: chain,
      client_chain: chain
    }

    %{state: state, mud_peer_socket: mud_peer_socket, ping_pid: ping_pid}
  end

  describe "Req. 8 — Eclipse.Ping/Pong round-trip" do
    test "client-emitted GMCP Eclipse.Ping {} does NOT reach the MUD server (gag at proxy→server boundary)",
         %{state: state, mud_peer_socket: mud_peer} do
      ping_bytes = <<0xFF, 0xFA, 0xC9>> <> "Eclipse.Ping {}" <> <<0xFF, 0xF0>>

      # Allow MockTransport.send for the Pong (we don't assert on it here —
      # the next test pins that path). Stub-style for permissive call counting.
      stub(Eclipse.MockTransport, :send, fn _socket, _bytes -> :ok end)

      task =
        Task.async(fn ->
          case :gen_tcp.recv(mud_peer, 0, 200) do
            {:ok, bytes} -> bytes
            other -> other
          end
        end)

      {:noreply, _new_state} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, ping_bytes}, state)

      # The MUD must NOT receive any bytes — the
      # `oc_match {:gmcp, "Eclipse.Ping"}, :client, :gag` decorator
      # (positional-flag DSL) set the segment's :gag flag, so
      # run_client_chain_and_emit/2 contributed zero bytes to the server.
      assert Task.await(task, 1_000) == {:error, :timeout},
             "Eclipse.Ping {} leaked to the MUD server — gag at proxy→server boundary failed"
    end

    test "client-emitted GMCP Eclipse.Ping {} causes the client to receive GMCP Eclipse.Pong {ts: <integer>} within one event tick",
         %{state: state} do
      ping_bytes = <<0xFF, 0xFA, 0xC9>> <> "Eclipse.Ping {}" <> <<0xFF, 0xF0>>

      test_pid = self()

      # Mox.expect on the client-bound Pong write. The handler calls
      # ConnectionHandler.inject/2 which sends `{:inject, pong}` to the conn
      # pid (= self() in this test), and the {:inject, ...} handle_info
      # clause writes via state.transport.send to client_socket.
      expect(Eclipse.MockTransport, :send, fn socket, bytes ->
        send(test_pid, {:client_send, socket, bytes})
        :ok
      end)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, ping_bytes}, state)

      # The {:inject, pong} message arrives via handle_info; the test process
      # must process it. We simulate this by re-invoking handle_info with the
      # injected message (the conn pid in production is a real ConnectionHandler
      # process whose mailbox does this naturally).
      assert_receive {:inject, %Eclipse.Segment{source: :server, header: "Eclipse.Pong"} = pong},
                     500

      {:noreply, _} = Eclipse.ConnectionHandler.handle_info({:inject, pong}, state)

      assert_receive {:client_send, socket, bytes}, 500
      assert socket == state.client_socket
      # GMCP envelope: IAC SB GMCP "Eclipse.Pong " <json> IAC SE
      assert <<0xFF, 0xFA, 0xC9, "Eclipse.Pong ", _rest::binary>> = bytes
      assert bytes =~ "Eclipse.Pong"
    end

    test "Eclipse.Pong body contains a :ts key whose value is a positive integer (System.system_time(:millisecond))",
         %{state: state} do
      ping_bytes = <<0xFF, 0xFA, 0xC9>> <> "Eclipse.Ping {}" <> <<0xFF, 0xF0>>
      stub(Eclipse.MockTransport, :send, fn _socket, _bytes -> :ok end)

      ts_before = System.system_time(:millisecond)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, ping_bytes}, state)

      assert_receive {:inject, %Eclipse.Segment{header: "Eclipse.Pong", body: body}}, 500

      assert is_map(body)
      assert is_integer(body.ts) or is_integer(body[:ts])
      ts = body.ts
      assert ts >= ts_before
      assert ts <= System.system_time(:millisecond)
    end
  end

  describe "Req. 8 — gag boundary" do
    test "Eclipse.MockTransport.send is NOT called on server_socket with bytes containing \"Eclipse.Ping\"",
         %{state: state, mud_peer_socket: mud_peer} do
      ping_bytes = <<0xFF, 0xFA, 0xC9>> <> "Eclipse.Ping {}" <> <<0xFF, 0xF0>>
      stub(Eclipse.MockTransport, :send, fn _socket, _bytes -> :ok end)

      task =
        Task.async(fn ->
          case :gen_tcp.recv(mud_peer, 0, 200) do
            {:ok, bytes} -> bytes
            other -> other
          end
        end)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, ping_bytes}, state)

      result = Task.await(task, 1_000)
      assert result == {:error, :timeout}

      # Even if some bytes arrived, they MUST NOT contain "Eclipse.Ping"
      # (paranoia: should be unreachable given the timeout above).
      case result do
        bytes when is_binary(bytes) -> refute bytes =~ "Eclipse.Ping"
        _ -> :ok
      end
    end

    test "Eclipse.MockTransport.send IS called on client_socket with bytes containing \"Eclipse.Pong\"",
         %{state: state} do
      ping_bytes = <<0xFF, 0xFA, 0xC9>> <> "Eclipse.Ping {}" <> <<0xFF, 0xF0>>
      test_pid = self()

      expect(Eclipse.MockTransport, :send, fn socket, bytes ->
        send(test_pid, {:client_send, socket, bytes})
        :ok
      end)

      {:noreply, _} =
        Eclipse.ConnectionHandler.handle_info({:tcp, state.client_socket, ping_bytes}, state)

      assert_receive {:inject, %Eclipse.Segment{} = pong}, 500
      {:noreply, _} = Eclipse.ConnectionHandler.handle_info({:inject, pong}, state)

      assert_receive {:client_send, socket, bytes}, 500
      assert socket == state.client_socket
      assert bytes =~ "Eclipse.Pong"
    end
  end
end
