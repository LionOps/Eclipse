defmodule Eclipse.Application do
  @moduledoc """
  Eclipse OTP Application.
  Starts the Ranch TCP listener and the supervision tree.
  """
  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    # Start as a named node in :dev for IEx remote shell access (NET-10).
    # In non-dev environments, node_name is not configured and we skip naming.
    case Application.get_env(:eclipse, :node_name) do
      nil ->
        :ok

      node_name ->
        cookie = Application.get_env(:eclipse, :node_cookie, :eclipse_dev)

        case Node.start(node_name, name_domain: :longnames) do
          {:ok, _} ->
            Node.set_cookie(cookie)

          {:error, reason} ->
            Logger.warning(
              "Eclipse: could not start distributed node (#{inspect(reason)}) — " <>
                "IEx remote shell unavailable. Is epmd running?"
            )
        end
    end

    listen_port = Application.fetch_env!(:eclipse, :listen_port)

    children = [
      Eclipse.PluginRegistry.child_spec([]),
      Eclipse.PluginSupervisor,
      Eclipse.PluginManager,
      Eclipse.Listener.child_spec(port: listen_port)
    ]

    opts = [strategy: :one_for_one, name: Eclipse.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
