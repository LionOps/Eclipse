import Config

# Test environment overrides. Production loads `mud_host`, `mud_port`, and
# `listen_port` from the active profile TOML (see Eclipse.Application.start/2);
# tests bypass profile loading via `framework_plugins_only: true` and either
# rely on the keys below or set them per-test via Application.put_env in their
# own setup blocks.
#
# `listen_port: 0` lets the OS pick a free port.
config :eclipse,
  framework_plugins_only: true,
  listen_port: 0,
  mud_host: "127.0.0.1",
  mud_port: 23,
  profiles_dir: "test/fixtures/profiles",
  # Crash-safety tests intentionally crash PipelineCrasher / Crasher plugins
  # many times across multiple test cases in quick succession. The default
  # max_restarts: 5 (in 60 seconds) is too low for the test suite — it causes
  # PluginSupervisor to terminate after 5 accumulated crashes, killing all
  # plugins including ones still needed by subsequent tests. Setting a high
  # limit for test env avoids this.
  plugin_supervisor_max_restarts: 100
