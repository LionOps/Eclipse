defmodule Eclipse.RanchTransport do
  @moduledoc """
  Implements Eclipse.Transport for the Ranch-managed client socket.
  Wraps :ranch_tcp transport calls.

  Use this module for the client socket (Ranch-managed).
  Use :gen_tcp directly for the server socket (plain gen_tcp connection).
  """

  @behaviour Eclipse.Transport

  @impl Eclipse.Transport
  def send(socket, data) do
    :ranch_tcp.send(socket, data)
  end

  @impl Eclipse.Transport
  def setopts(socket, opts) do
    :ranch_tcp.setopts(socket, opts)
  end

  @impl Eclipse.Transport
  def close(socket) do
    :ranch_tcp.close(socket)
  end

  @impl Eclipse.Transport
  def controlling_process(socket, pid) do
    :ranch_tcp.controlling_process(socket, pid)
  end
end
