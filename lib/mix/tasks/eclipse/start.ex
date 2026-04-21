defmodule Mix.Tasks.Eclipse.Start do
  @shortdoc "Start the Eclipse proxy"

  @moduledoc """
  Starts the Eclipse MUD proxy.

      mix eclipse.start --profile <name>

  ## Options

    * `--profile` - Character profile to load (required unless ECLIPSE_PROFILE is set)
    * `--name` - Erlang node name for IEx remote shell access (default: eclipse@127.0.0.1)

  ## Examples

      mix eclipse.start --profile aetolia
      mix eclipse.start --profile aetolia --name eclipse@127.0.0.1
      ECLIPSE_PROFILE=aetolia mix eclipse.start

  Connect from another terminal:

      mix eclipse.connect

  """

  use Mix.Task

  @requirements ["app.config"]

  @node_name :"eclipse@127.0.0.1"
  @node_cookie :eclipse_dev

  @impl Mix.Task
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: [profile: :string, name: :string])

    case opts[:profile] || System.get_env("ECLIPSE_PROFILE") do
      nil ->
        available = Eclipse.Config.list_profiles()

        Mix.raise("""
        No profile specified. Use:
          mix eclipse.start --profile <name>
        Or set the ECLIPSE_PROFILE environment variable.
        Available profiles: #{inspect(available)}
        """)

      profile ->
        System.put_env("ECLIPSE_PROFILE", profile)
    end

    node_name = String.to_atom(opts[:name] || to_string(@node_name))
    System.cmd("epmd", ["-daemon"], stderr_to_stdout: true)

    case Node.start(node_name, :longnames) do
      {:ok, _} ->
        Node.set_cookie(@node_cookie)
        Mix.shell().info("Node started — connect with: mix eclipse.connect")

      {:error, {:already_started, _}} ->
        :ok

      {:error, reason} ->
        Mix.shell().info("Could not start node (#{inspect(reason)}) — remote shell unavailable")
    end

    Mix.Task.run("app.start")
    Process.sleep(:infinity)
  end
end
