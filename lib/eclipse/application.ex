defmodule Eclipse.Application do
  @moduledoc """
  Eclipse OTP Application.
  Starts the Ranch TCP listener and the supervision tree.
  """
  use Application
  require Logger

  # `Mix.env()` resolves at COMPILE time and is baked into the BEAM file.
  # In a prod release Mix is not loaded, so a runtime `Mix.env/0` call would
  # crash; capturing the value here means we make exactly one Mix call —
  # during compile — and store the result as a literal atom in the module.
  @compile_env Mix.env()

  @impl true
  def start(_type, _args) do
    {listen_port, plugin_list} = resolve_startup_config()

    children = build_children(@compile_env, listen_port)

    opts = [strategy: :one_for_one, name: Eclipse.Supervisor]
    {:ok, sup_pid} = Supervisor.start_link(children, opts)

    Logger.info("Eclipse proxy listening on port #{listen_port}")

    # Load plugins after supervisor is running (PluginManager must be started first).
    # Framework-shipped processes: Eclipse.Plugins.Ping, Eclipse.Plugins.CommandQueue
    # (loaded via PluginManager below), and Eclipse.BT.Loop (plain GenServer started
    # directly in the supervision tree above — no __eclipse_deps__ call required).
    # Either plugin may be retired before v1, at which point an empty plugin_list is
    # legitimate. Guard the load + log so an empty list is a clean no-op.
    unless Enum.empty?(plugin_list) do
      Eclipse.PluginManager.load(plugin_list)
      plugin_names = Enum.map_join(plugin_list, ", ", fn {m, _} -> inspect(m) end)
      Logger.info("Loaded #{length(plugin_list)} plugin(s): #{plugin_names}")
    end

    {:ok, sup_pid}
  end

  @doc false
  # Returns the supervision tree's children list for the given env. Exposed
  # as `def` (not `defp`) so the dev-only test in
  # `test/eclipse/file_watcher_test.exs` can call it directly and assert
  # FileWatcher's presence in `:dev` and absence in `:test`/`:prod` without
  # spinning up a real supervisor. `@doc false` keeps it out of the public
  # docs surface — same convention as `Eclipse.Reload.try_compile/2` and
  # several internal helpers in Phoenix.
  @spec build_children(atom(), pos_integer()) :: [Supervisor.child_spec() | module()]
  def build_children(env, listen_port) do
    base = [
      Eclipse.PluginRegistry.child_spec([]),
      # Eclipse.EventRegistry is the dedicated pub/sub registry for
      # Eclipse.Events.subscribe/publish. Keeping it separate from
      # Eclipse.PluginRegistry means event subscribers (e.g. Eclipse.BT.Loop)
      # do not appear in the plugin process registry.
      Eclipse.EventRegistry.child_spec([]),
      Eclipse.PluginSupervisor,
      # PluginManager is the ETS heir for the trigger tables, so it MUST start
      # before TriggerDispatcher whose `handle_continue(:create_tables, _)`
      # uses Process.whereis(Eclipse.PluginManager) to wire the heir option.
      Eclipse.PluginManager,
      Eclipse.Middleware.TriggerDispatcher,
      # Eclipse.Timers is a singleton GenServer providing imperative timer
      # scheduling for plugin authors. It has no ETS dependency and is
      # placed after TriggerDispatcher to preserve the visual order
      # PluginRegistry → PluginSupervisor → PluginManager → TriggerDispatcher
      # → Timers → BT.Loop → Listener.
      Eclipse.Timers,
      # Eclipse.BT.Loop is a framework-shipped plain GenServer (not an Eclipse.Plugin).
      # Placed after Timers (and thus after PluginManager + TriggerDispatcher) so its
      # ETS heir wiring in handle_continue(:setup) can find PluginManager. Starts
      # dormant — no-op until route plugins register segments via register_segment/2.
      Eclipse.BT.Loop,
      Eclipse.Listener.child_spec(port: listen_port)
    ]

    # Eclipse.FileWatcher is dev-only — never enters the supervision tree in
    # `:test` or `:prod`. The file_system dep is scoped to dev/test for
    # transitive-resolver reasons (credo brings it as an optional dep with
    # the same scope) but the watcher process itself is gated here so prod
    # builds never run an inotify listener.
    if env == :dev do
      base ++ [Eclipse.FileWatcher]
    else
      base
    end
  end

  # Two startup paths:
  #
  #   1. `framework_plugins_only: true` — test-mode escape hatch. No TOML
  #      profile is read; the framework-shipped Ping and CommandQueue plugins
  #      are the only plugins loaded. Tests that need additional plugins call
  #      Eclipse.PluginManager.load/1 from their own setup blocks. This
  #      branch exists because tests set mud_host/mud_port via
  #      Application.put_env in their own setup blocks (see
  #      connection_handler_test.exs); listen_port comes from Application env
  #      (set via config/test.exs).
  #
  #   2. Profile path (production) — load profile TOML from disk, merge
  #      per-plugin config + persisted state, build the autoload list.
  #      Eclipse.Plugins.Ping and Eclipse.Plugins.CommandQueue are prepended
  #      to the autoload list so they ship regardless of profile contents.
  defp resolve_startup_config do
    if Application.get_env(:eclipse, :framework_plugins_only, false) do
      listen_port = Application.get_env(:eclipse, :listen_port, 7777)
      {listen_port, [{Eclipse.Plugins.Ping, []}, {Eclipse.Plugins.CommandQueue, []}]}
    else
      # Load profile: CLI arg → ECLIPSE_PROFILE env → crash with clear message.
      profile_name = resolve_profile_name()

      {:ok, profile} =
        case Eclipse.Config.load_profile(profile_name) do
          {:ok, p} ->
            {:ok, p}

          {:error, reason} ->
            raise "Eclipse: failed to load profile '#{profile_name}' — #{inspect(reason)}"
        end

      # Load per-plugin TOML config overrides (user-authored) and persisted state.
      # State takes precedence over user config for the same keys.
      plugin_configs = Eclipse.Config.load_plugin_configs(profile_name)
      plugin_state = Eclipse.Config.load_plugin_state(profile_name)

      # Put profile values in Application env so ConnectionHandler.init/1 continues
      # reading from Application env at connection time (no changes to ConnectionHandler needed).
      # Guard against missing required keys with clear error messages instead of
      # FunctionClauseError from nil["key"] access.
      server =
        Map.get(profile, "server") ||
          raise "Eclipse: profile '#{profile_name}' is missing required [server] section"

      mud_host =
        Map.get(server, "host") ||
          raise "Eclipse: profile '#{profile_name}' is missing server.host"

      mud_port =
        Map.get(server, "port") ||
          raise "Eclipse: profile '#{profile_name}' is missing server.port"

      listen_port =
        Map.get(profile, "listen_port") ||
          raise "Eclipse: profile '#{profile_name}' is missing listen_port"

      Application.put_env(:eclipse, :mud_host, mud_host)
      Application.put_env(:eclipse, :mud_port, mud_port)

      # Build [{module, validated_opts}] tuples for PluginManager.load/1
      plugin_modules = get_in(profile, ["plugins", "autoload"]) || []

      profile_plugins =
        Enum.map(plugin_modules, fn mod_str ->
          module = Module.concat([mod_str])

          case Code.ensure_loaded(module) do
            {:module, _} ->
              config_key = Eclipse.Config.module_to_config_key(module)

              overrides =
                Map.merge(
                  Map.get(plugin_configs, config_key, %{}),
                  Map.get(plugin_state, config_key, %{})
                )

              opts = Eclipse.Config.build_plugin_opts(module, overrides)
              {module, opts}

            {:error, reason} ->
              raise "Eclipse: plugin #{mod_str} listed in profile but could not be loaded (#{reason}). " <>
                      "Check your profile's plugins.autoload list."
          end
        end)

      # Eclipse.Plugins.Ping and Eclipse.Plugins.CommandQueue are framework-shipped:
      # regular plugin modules autoloaded by Application rather than opt-in via
      # profile autoload. Prepended so they load regardless of profile.
      plugin_list = [
        {Eclipse.Plugins.Ping, []},
        {Eclipse.Plugins.CommandQueue, []} | profile_plugins
      ]

      {listen_port, plugin_list}
    end
  end

  defp resolve_profile_name do
    name =
      case System.get_env("ECLIPSE_PROFILE") do
        nil ->
          available = Eclipse.Config.list_profiles()

          raise """
          Eclipse: no profile specified. Use:
            mix eclipse.start --profile <name>
          Or set the ECLIPSE_PROFILE environment variable.
          Available profiles: #{inspect(available)}
          """

        n ->
          n
      end

    # ASVS V5 input validation: reject path traversal attempts in profile name.
    # Profile names must be simple directory names — no slashes, no dot-dot, no leading dots.
    if String.contains?(name, "/") or String.contains?(name, "..") or
         String.starts_with?(name, ".") do
      raise "Eclipse: invalid profile name '#{name}' — profile names must be simple directory names (no '/', no '..', no leading '.')"
    end

    name
  end
end
