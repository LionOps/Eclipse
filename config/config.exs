import Config

# Phase 1 stub configuration.
# Phase 4 profiles will supersede mud_host, mud_port, and likely listen_port.
# listen_port: local port the proxy binds — clients (e.g., Mudlet) connect here
# mud_host: MUD server hostname
# mud_port: MUD server port (Aetolia standard is 23)
config :eclipse,
  listen_port: 7777,
  mud_host: "aetolia.com",
  mud_port: 23

# Logger defaults. Logger is part of the Elixir stdlib (no extra dep needed).
# Set :info to avoid debug noise from Ranch internals during normal operation.
# Use `Logger.configure(level: :debug)` at runtime if deeper tracing is needed.
config :logger, level: :info
