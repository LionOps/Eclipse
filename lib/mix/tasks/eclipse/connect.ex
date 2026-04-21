defmodule Mix.Tasks.Eclipse.Connect do
  @shortdoc "Print the IEx remote shell command for a running Eclipse proxy"

  @moduledoc """
  Prints the IEx remote shell command to connect to a running Eclipse proxy.

      mix eclipse.connect

  Requires a proxy started with `mix eclipse.start --profile <name>` to already
  be running. Copy and run the printed command in your terminal.
  """

  use Mix.Task

  @impl Mix.Task
  def run(_args) do
    System.cmd("epmd", ["-daemon"], stderr_to_stdout: true)

    iex = System.find_executable("iex") || "iex"

    Mix.shell().info("""

    Run this in a new terminal to connect:

      #{iex} --name debug@127.0.0.1 --cookie eclipse_dev --remsh eclipse@127.0.0.1

    """)
  end
end
