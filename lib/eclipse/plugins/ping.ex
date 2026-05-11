defmodule Eclipse.Plugins.Ping do
  @moduledoc """
  Built-in `Eclipse.Ping` / `Eclipse.Pong` smoke-test plugin (Phase 6 — D-12).

  This is the canonical worked example for the bidirectional `Eclipse.*` GMCP
  primitive. Every future `Eclipse.Plugin.*` / `Eclipse.Trigger.*` /
  `Eclipse.Config.*` command will follow this exact shape:

    1. An `oc_match` decorator on a client-direction GMCP package with the
       positional `:client, :gag` flags, so the package never
       reaches the MUD server.
    2. An arity-4 handler that constructs a reply segment and emits it back
       to the client via `Eclipse.ConnectionHandler.inject/2`.

  Wire round-trip:

    Mudlet --[GMCP `Eclipse.Ping {}`]--> proxy
        client TCP path:
          state.client_parser → process_client_events/2 → :gmcp source: :client
          → state.client_chain (TriggerDispatcher)
          → oc_match {:gmcp, "Eclipse.Ping"}, :client, :gag
          → segment is gagged at the proxy→server boundary (never forwarded)
          → notify {:trigger_match, :on_ping, ctx, seg, conn_pid}
          → Eclipse.Plugins.Ping.on_ping/4
          → ConnectionHandler.inject(conn_pid, Pong)
          → handle_info({:inject, %Segment{source: :server} = pong}, state)
          → encode + write to state.client_socket
    Mudlet <--[GMCP `Eclipse.Pong {ts: <ms>}`]-- proxy

  Dependencies traversed: Plan 02 (Segment.gmcp/3 + :terminator),
  Plan 04A (bidirectional dispatcher, 6 direction-tagged buckets), Plan 04B
  (5-tuple notify + cursor advance machinery for chain markers), Plan 05
  (`oc_match` decorator + auto-injected arity-4 handle_info), Plan 06
  (client-direction TelnetParser → GmcpParser path AND ConnectionHandler.inject/2).
  """
  use Eclipse.Plugin, name: :eclipse_ping, deps: []

  alias Eclipse.{ConnectionHandler, Segment}

  # `:gag` keeps the Eclipse-namespaced GMCP from leaking to the MUD (the MUD
  # doesn't know Eclipse.*); `on_ping` produces the Pong reply via
  # ConnectionHandler.inject/2. Both are required — a bare gag without a
  # handler would silently swallow the ping with no response.
  oc_match({:gmcp, "Eclipse.Ping"}, :client, :gag)

  @doc """
  Handle a client-emitted `Eclipse.Ping {}` GMCP package. Constructs a
  `Segment.gmcp("Eclipse.Pong", %{ts: <ms>}, :server)` reply and routes it
  to the client socket via `ConnectionHandler.inject/2` (D-10/D-11 — raw
  write, bypasses the middleware chain).

  Returns `{:ok, state}` so the auto-injected `handle_info` clause stays
  happy. State is unchanged — Ping carries no per-connection memory in v1.
  """
  @spec on_ping(term(), Eclipse.Segment.t(), pid() | nil, map()) :: {:ok, map()}
  def on_ping(_captures, _seg, conn_pid, state) when is_pid(conn_pid) do
    pong = Segment.gmcp("Eclipse.Pong", %{ts: System.system_time(:millisecond)}, :server)
    ConnectionHandler.inject(conn_pid, pong)
    {:ok, state}
  end

  # Defensive: if conn_pid is nil (test scaffolding or future direct invocation),
  # skip the inject. Avoids crashing the plugin GenServer on an unexpected
  # dispatch shape — the trigger_match envelope always carries a real conn_pid
  # in production (notify/4 in Plan 04B passes self() from the conn process).
  def on_ping(_captures, _seg, nil, state), do: {:ok, state}
end
