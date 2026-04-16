defmodule Eclipse.ProxyIntegrationTest do
  use ExUnit.Case, async: false

  @moduledoc """
  Integration tests for bidirectional byte forwarding (NET-03).
  Tests the full path: mock server → proxy → test client and reverse.
  """

  setup do
    {:ok, server_listen_socket} =
      :gen_tcp.listen(0, [:binary, {:packet, :raw}, {:active, false}, {:reuseaddr, true}])

    {:ok, server_port} = :inet.port(server_listen_socket)

    Application.put_env(:eclipse, :mud_host, "127.0.0.1")
    Application.put_env(:eclipse, :mud_port, server_port)

    proxy_port = get_proxy_port()

    {:ok, client_socket} =
      :gen_tcp.connect({127, 0, 0, 1}, proxy_port, [:binary, {:packet, :raw}, {:active, false}])

    {:ok, server_socket} = :gen_tcp.accept(server_listen_socket, 1_000)

    on_exit(fn ->
      :gen_tcp.close(client_socket)
      :gen_tcp.close(server_socket)
      :gen_tcp.close(server_listen_socket)
      Application.put_env(:eclipse, :mud_host, "aetolia.com")
      Application.put_env(:eclipse, :mud_port, 23)
    end)

    %{client_socket: client_socket, server_socket: server_socket}
  end

  test "bytes flow from mock server to client unchanged", %{
    client_socket: client_socket,
    server_socket: server_socket
  } do
    data = "Hello from MUD server\r\n"
    :gen_tcp.send(server_socket, data)

    {:ok, received} = :gen_tcp.recv(client_socket, byte_size(data), 1_000)
    assert received == data
  end

  test "bytes flow from client to mock server unchanged", %{
    client_socket: client_socket,
    server_socket: server_socket
  } do
    data = "say Hello world\n"
    :gen_tcp.send(client_socket, data)

    {:ok, received} = :gen_tcp.recv(server_socket, byte_size(data), 1_000)
    assert received == data
  end

  test "large text payload forwarded without corruption", %{
    client_socket: client_socket,
    server_socket: server_socket
  } do
    # Phase 2: proxy routes server bytes through TelnetParser. Random bytes containing
    # 0xFF (IAC) are interpreted as telnet commands, not forwarded verbatim — this is
    # correct behaviour. Use printable ASCII to verify large payloads pass through intact.
    data = String.duplicate("abcdefghijklmnopqrstuvwxyz0123456789\r\n", 1_638)
    :gen_tcp.send(server_socket, data)

    received = recv_all(client_socket, byte_size(data))
    assert received == data
  end

  defp get_proxy_port do
    case :ranch.get_port(Eclipse.Listener) do
      port when is_integer(port) -> port
      _ -> Application.fetch_env!(:eclipse, :listen_port)
    end
  end

  defp recv_all(socket, total_bytes), do: recv_all(socket, total_bytes, <<>>)
  defp recv_all(_socket, remaining, acc) when remaining <= 0, do: acc

  defp recv_all(socket, remaining, acc) do
    {:ok, chunk} = :gen_tcp.recv(socket, 0, 2_000)
    recv_all(socket, remaining - byte_size(chunk), acc <> chunk)
  end
end
