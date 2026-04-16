import Config

# IEx remote shell access (NET-10).
# In :dev, start the proxy as a named Erlang node so a second terminal can attach:
#   iex --name debug@127.0.0.1 --cookie eclipse_dev --remsh eclipse@127.0.0.1
#
# Node.start/2 is called in Application.start/2 (not here).
# runtime.exs only provides the config values; Application reads them at startup.
if config_env() == :dev do
  config :eclipse,
    node_name: :"eclipse@127.0.0.1",
    node_cookie: :eclipse_dev
end
