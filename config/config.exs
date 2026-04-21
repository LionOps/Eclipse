import Config

# Phase 4: mud_host, mud_port, and listen_port are now loaded from the active profile TOML.
# See priv/profiles/<name>/profile.toml and Eclipse.Application.start/2.

# Logger defaults. Logger is part of the Elixir stdlib (no extra dep needed).
# Set :info to avoid debug noise from Ranch internals during normal operation.
# Use `Logger.configure(level: :debug)` at runtime if deeper tracing is needed.
config :logger, level: :info

# Test environment: skip profile loading so the application starts without a profile file.
# Tests that start ConnectionHandler directly set mud_host/mud_port via Application.put_env
# in their own setup blocks. listen_port: 0 lets the OS pick a free port.
if Mix.env() == :test do
  config :eclipse,
    skip_profile_loading: true,
    listen_port: 0,
    mud_host: "127.0.0.1",
    mud_port: 23,
    profiles_dir: "test/fixtures/profiles"
end
