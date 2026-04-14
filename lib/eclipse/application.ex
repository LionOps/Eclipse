defmodule Eclipse.Application do
  @moduledoc """
  Eclipse OTP Application.
  Starts the Ranch TCP listener and the supervision tree.
  Phase 1: bare TCP proxy (no protocol parsing).
  """
  use Application

  @impl true
  def start(_type, _args) do
    listen_port = Application.fetch_env!(:eclipse, :listen_port)

    children = [
      Eclipse.Listener.child_spec(port: listen_port)
    ]

    opts = [strategy: :one_for_one, name: Eclipse.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
