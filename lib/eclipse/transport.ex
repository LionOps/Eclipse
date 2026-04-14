defmodule Eclipse.Transport do
  @moduledoc """
  Behaviour for the client-facing TCP transport.
  Production: Eclipse.RanchTransport (wraps :ranch_tcp).
  Test: Eclipse.MockTransport (Mox-generated stub).

  The client socket is Ranch-managed and must use transport callbacks.
  The server socket is plain :gen_tcp — do NOT use this behaviour for it.

  Callbacks:
    send/2             — send data to the socket
    setopts/2          — set socket options (e.g., active: :once after each recv)
    close/1            — close the socket
    controlling_process/2 — transfer socket ownership to the handler pid.
                           Ranch 2.x requires this after handshake so the
                           ConnectionHandler process receives {:tcp, ...} messages
                           rather than the Ranch acceptor.
  """

  @callback send(socket :: port(), data :: binary()) :: :ok | {:error, term()}
  @callback setopts(socket :: port(), opts :: keyword()) :: :ok | {:error, term()}
  @callback close(socket :: port()) :: :ok
  @callback controlling_process(socket :: port(), pid :: pid()) :: :ok | {:error, term()}
end
