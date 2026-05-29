defmodule Eclipse.ConfigCommandTest do
  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag :per03

  import Mox

  setup :set_mox_from_context
  setup :verify_on_exit!

  # Build a real socket pair for direct handle_info/2 testing.
  # server_socket (connect side) is what ConnectionHandler writes game commands to.
  # server_peer (accept side) is the recv endpoint — data sent to server_socket
  # arrives here, letting tests assert what ConnectionHandler forwarded to the server.
  setup do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listener)
    {:ok, server_socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, server_peer} = :gen_tcp.accept(listener, 1_000)
    :gen_tcp.close(listener)

    on_exit(fn ->
      :gen_tcp.close(server_socket)
      :gen_tcp.close(server_peer)
    end)

    state = %{
      client_socket: server_peer,
      server_socket: server_socket,
      transport: Eclipse.MockTransport,
      server_parser: %Eclipse.TelnetParser{},
      client_parser: %Eclipse.TelnetParser{},
      line_buffer: %Eclipse.LineBuffer{},
      # Client-direction LineBuffer in :client mode.
      client_line_buffer: %Eclipse.LineBuffer{source: :client},
      # Empty chains — no middleware loaded for these tests.
      server_chain: [],
      client_chain: []
    }

    %{state: state, server_socket: server_socket, server_peer: server_peer}
  end

  describe "client→server passthrough (no middleware)" do
    # Client bytes flow through the client middleware chain (empty here) and
    # are forwarded verbatim to the server socket (Req. 2). The client→proxy
    # command surface is an outbound GMCP Eclipse.* package (STR-07).
    test "regular game command IS forwarded to server socket", %{
      state: state,
      server_peer: server_peer
    } do
      Eclipse.MockTransport
      |> expect(:setopts, fn _socket, [active: :once] -> :ok end)

      Eclipse.ConnectionHandler.handle_info(
        {:tcp, state.client_socket, "attack rat\r\n"},
        state
      )

      assert {:ok, "attack rat\r\n"} = :gen_tcp.recv(server_peer, 0, 100)
    end
  end
end
