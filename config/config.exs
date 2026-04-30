import Config

# Phase 4: mud_host, mud_port, and listen_port are loaded from the active
# profile TOML in production. See priv/profiles/<name>/profile.toml and
# Eclipse.Application.start/2.

# Logger defaults. Logger is part of the Elixir stdlib (no extra dep needed).
# Set :info to avoid debug noise from Ranch internals during normal operation.
# Use `Logger.configure(level: :debug)` at runtime if deeper tracing is needed.
config :logger, level: :info

# Per-environment overrides. Only :test currently has compile-time config —
# :dev and :prod settings live in runtime.exs. Add config/dev.exs or
# config/prod.exs and extend the guard below if either grows compile-time
# config later.
if config_env() == :test do
  import_config "test.exs"
end
