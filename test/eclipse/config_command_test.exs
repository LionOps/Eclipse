defmodule Eclipse.ConfigCommandTest do
  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag :per03

  alias Eclipse.TestPlugin.CommandRecorder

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
      line_buffer: %Eclipse.LineBuffer{}
    }

    %{state: state, server_socket: server_socket, server_peer: server_peer}
  end

  describe "Proxy command intercept behavior" do
    test "proxy command is NOT forwarded to server socket",
         %{state: state, server_peer: server_peer} do
      Eclipse.MockTransport
      |> expect(:setopts, fn _socket, [active: :once] -> :ok end)

      result =
        Eclipse.ConnectionHandler.handle_info(
          {:tcp, state.client_socket, "#eclipse setmount horse\r\n"},
          state
        )

      assert {:noreply, ^state} = result

      # Timeout confirms nothing was forwarded to the server.
      assert :gen_tcp.recv(server_peer, 0, 100) == {:error, :timeout}
    end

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

    test "proxy command dispatches to running plugins via PluginManager",
         %{state: state} do
      {pm_pid, owned} =
        case Eclipse.PluginManager.start_link([]) do
          {:ok, pid} -> {pid, true}
          {:error, {:already_started, pid}} -> {pid, false}
        end

      # Start a command-recording plugin. It registers in Eclipse.PluginRegistry
      # via handle_continue, so PluginManager.dispatch_command reaches it.
      {:ok, plugin_pid} = CommandRecorder.start_link([])

      on_exit(fn ->
        if Process.alive?(plugin_pid), do: GenServer.stop(plugin_pid)
        if owned and Process.alive?(pm_pid), do: GenServer.stop(pm_pid)
      end)

      Eclipse.MockTransport
      |> expect(:setopts, fn _socket, [active: :once] -> :ok end)

      Eclipse.ConnectionHandler.handle_info(
        {:tcp, state.client_socket, "#eclipse setmount horse\r\n"},
        state
      )

      # Drain the plugin's mailbox synchronously before reading state.
      plugin_state = :sys.get_state(plugin_pid)
      assert plugin_state.last_command == "#eclipse setmount horse"
    end
  end
end
