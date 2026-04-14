defmodule Eclipse.Listener do
  @moduledoc """
  Wraps the Ranch TCP listener as an OTP child spec.
  Embeds Ranch into the application supervision tree (embedded mode).

  Ranch accepts incoming client connections on listen_port and hands
  each connection off to Eclipse.ConnectionHandler.

  Security: listener binds to 127.0.0.1 only (local proxy — not exposed to network).

  max_connections: 1 — Eclipse is a single-user proxy (D-01: one client, one connection).
  This is intentional. If a second client connects while a session is active, Ranch will
  accept the TCP handshake but queue the connection internally until the current session
  ends. The second client will appear to stall (not get ECONNREFUSED). This limit
  prevents accidentally running multiple parallel sessions against the same MUD character,
  which can cause game-side issues (duplicate login, combat confusion, etc.).

  Effective socket mode on accepted sockets (set by Ranch 2.x internally):
  - binary       — Ranch passes `binary` in its DefaultOptions to gen_tcp.listen
  - {packet, raw} — gen_tcp default; no framing — correct for raw telnet byte streams
  - {active, false} — Ranch sets active: false on the listen socket; ConnectionHandler
    then calls setopts(active: :once) to enable one-at-a-time delivery with backpressure
  """

  def child_spec(opts) do
    port = Keyword.fetch!(opts, :port)

    :ranch.child_spec(
      __MODULE__,
      :ranch_tcp,
      %{
        # Ranch 2.x manages binary/active/packet options internally via its transport
        # defaults. Only inet-level socket options (port, ip) are set here.
        # binary and {active, false} are injected by ranch_tcp.prepare_socket_opts/2.
        # {packet, :raw} is the gen_tcp default (no framing) — correct for telnet.
        socket_opts: [
          port: port,
          ip: {127, 0, 0, 1}
        ],
        max_connections: 1
      },
      Eclipse.ConnectionHandler,
      []
    )
  end
end
