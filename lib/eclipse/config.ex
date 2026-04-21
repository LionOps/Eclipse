defmodule Eclipse.Config do
  @moduledoc """
  Pure-function config I/O module. No GenServer — reads/writes TOML files on demand.

  Handles profile loading, per-plugin config loading, config merge/validation via
  NimbleOptions, and TOML write-back for persistent plugin state.

  ## Profile directory layout

      <profiles_dir>/<name>/profile.toml               # server host/port, listen_port, autoload list
      <profiles_dir>/<name>/config/<plugin>.toml        # user-authored per-plugin config overrides
      <profiles_dir>/<name>/config/<plugin>.state.toml  # plugin-persisted runtime state (sibling to config)

  ## Safe key atomization (D-07)

  TOML files contain string keys. This module uses `String.to_existing_atom/1` guarded
  by an allow-list derived from the plugin's own schema — never `String.to_atom/1` on
  arbitrary user input. Unknown TOML keys are silently dropped before validation.

  ## Profiles directory

  Configurable via `Application.get_env(:eclipse, :profiles_dir)`.
  Defaults to `~/.config/eclipse/profiles` (XDG convention).
  """

  require Logger

  @doc """
  Returns the configured profiles base directory.

  Reads from `Application.get_env(:eclipse, :profiles_dir)`. Tests override
  this to point at a fixture directory via `config/config.exs`.
  """
  @spec profiles_dir() :: String.t()
  def profiles_dir do
    Application.get_env(:eclipse, :profiles_dir, Path.expand("~/.config/eclipse/profiles"))
  end

  @doc """
  Load a profile by name. Reads `<profiles_dir>/<name>/profile.toml`.

  Returns `{:ok, map}` on success or `{:error, reason}` on failure.
  """
  @spec load_profile(String.t()) :: {:ok, map()} | {:error, term()}
  def load_profile(name) do
    path = Path.join([profiles_dir(), name, "profile.toml"])

    case File.read(path) do
      {:ok, content} ->
        case TomlElixir.decode(content) do
          {:ok, _} = decoded ->
            decoded

          {:error, reason} ->
            Logger.warning(
              "Eclipse: Config.load_profile failed to decode #{path} — #{inspect(reason)}"
            )

            {:error, reason}
        end

      {:error, reason} ->
        Logger.warning("Eclipse: Config.load_profile failed to read #{path} — #{inspect(reason)}")

        {:error, reason}
    end
  end

  @doc """
  Load all user-authored per-plugin TOML config files for a profile.

  Reads all `*.toml` files in `<profiles_dir>/<profile_name>/config/`.
  Returns a map of plugin stem to config map: `%{"triage" => %{...}}`.

  Returns `%{}` if the config directory is missing — empty config dir is valid (D-02).
  Skips malformed TOML files with a warning log.

  These files are read-only from the framework's perspective. Use `persist/3` to write
  plugin runtime state, which goes to the separate `state/` subdirectory.
  """
  @spec load_plugin_configs(String.t()) :: map()
  def load_plugin_configs(profile_name) do
    config_dir = Path.join([profiles_dir(), profile_name, "config"])

    load_toml_dir(
      config_dir,
      &(String.ends_with?(&1, ".toml") and not String.ends_with?(&1, ".state.toml")),
      &Path.rootname/1,
      "Config.load_plugin_configs"
    )
  end

  @doc """
  Load all plugin-persisted state files for a profile.

  Reads all `*.state.toml` files in `<profiles_dir>/<profile_name>/state/`.
  Returns a map of plugin stem to state map: `%{"triage" => %{...}}`.

  Returns `%{}` if the state directory is missing (valid — no state persisted yet).
  State is written by `persist/3` and takes precedence over user config when merged.
  """
  @spec load_plugin_state(String.t()) :: map()
  def load_plugin_state(profile_name) do
    config_dir = Path.join([profiles_dir(), profile_name, "config"])

    load_toml_dir(
      config_dir,
      &String.ends_with?(&1, ".state.toml"),
      fn file -> file |> Path.rootname() |> Path.rootname() end,
      "Config.load_plugin_state"
    )
  end

  @doc """
  Build a validated keyword list of options for a plugin.

  Merges schema defaults with TOML string-keyed overrides, atomizes keys against the
  schema allow-list (D-07 safe atomization), and validates via NimbleOptions.

  Returns `[]` if the plugin has no `@eclipse_config` schema defined.
  Raises `NimbleOptions.ValidationError` if validated values are invalid.
  """
  @spec build_plugin_opts(module(), map()) :: keyword()
  def build_plugin_opts(module, toml_overrides) do
    schema = module.__eclipse_config__()

    if schema == [] do
      []
    else
      defaults =
        for {k, opts} <- schema, Keyword.has_key?(opts, :default), do: {k, opts[:default]}

      schema_keys = Keyword.keys(schema)

      safe_overrides =
        toml_overrides
        |> Enum.flat_map(fn {k, v} ->
          try do
            atom = String.to_existing_atom(k)
            if atom in schema_keys, do: [{atom, v}], else: []
          rescue
            ArgumentError -> []
          end
        end)

      merged = Keyword.merge(defaults, safe_overrides)
      NimbleOptions.validate!(merged, schema)
    end
  end

  @doc """
  Persist a plugin's runtime state map to its state file.

  Writes to `<profiles_dir>/<profile_name>/state/<plugin_name>.state.toml`.
  Creates the state directory if it does not exist.

  This file is managed exclusively by the framework — user-authored config
  lives in the separate `config/<plugin>.toml` file and is never overwritten here.

  Returns `:ok`.
  """
  @spec persist(String.t(), String.t(), map()) :: :ok
  def persist(profile_name, plugin_name, state_map) do
    if String.contains?(plugin_name, "/") or String.contains?(plugin_name, "..") or
         String.starts_with?(plugin_name, ".") do
      raise ArgumentError,
            "Eclipse.Config.persist/3: invalid plugin_name '#{plugin_name}' — " <>
              "must be a simple name (no '/', no '..', no leading '.')"
    end

    path = Path.join([profiles_dir(), profile_name, "config", "#{plugin_name}.state.toml"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, TomlElixir.encode!(state_map))
    :ok
  end

  @doc """
  List all valid profiles (directories containing a `profile.toml` file).

  Returns a list of profile name strings. Returns `[]` on error.
  """
  @spec list_profiles() :: [String.t()]
  def list_profiles do
    case File.ls(profiles_dir()) do
      {:ok, entries} ->
        Enum.filter(entries, fn name ->
          File.exists?(Path.join([profiles_dir(), name, "profile.toml"]))
        end)

      {:error, _reason} ->
        []
    end
  end

  @doc """
  Convert a plugin module atom to its config file stem.

  Drops the `Eclipse` prefix, underscores the remaining parts, and joins with `_`.

  ## Examples

      iex> Eclipse.Config.module_to_config_key(Eclipse.Triage)
      "triage"

      iex> Eclipse.Config.module_to_config_key(Eclipse.Combat.Battle)
      "combat_battle"

      iex> Eclipse.Config.module_to_config_key(Eclipse.Ui.Gauges)
      "ui_gauges"

  Public because `Eclipse.Application` and `Eclipse.Plugin` call it from outside
  this module.
  """
  @spec module_to_config_key(module()) :: String.t()
  def module_to_config_key(module) do
    module
    |> Module.split()
    |> tl()
    |> Enum.map_join("_", &Macro.underscore/1)
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Load all matching TOML files from a directory.
  # filter_fn   — predicate on filename (e.g. &String.ends_with?(&1, ".toml"))
  # name_fn     — function to derive the plugin stem from the filename
  # caller_name — used in warning log messages
  defp load_toml_dir(dir, filter_fn, name_fn, caller_name) do
    case File.ls(dir) do
      {:ok, files} ->
        Enum.reduce(files, %{}, fn file, acc ->
          if filter_fn.(file) do
            plugin_name = name_fn.(file)
            path = Path.join(dir, file)

            case File.read(path) do
              {:ok, content} ->
                case TomlElixir.decode(content) do
                  {:ok, data} ->
                    Map.put(acc, plugin_name, data)

                  {:error, reason} ->
                    Logger.warning(
                      "Eclipse: #{caller_name} skipping malformed #{path} — #{inspect(reason)}"
                    )

                    acc
                end

              {:error, reason} ->
                Logger.warning(
                  "Eclipse: #{caller_name} failed to read #{path} — #{inspect(reason)}"
                )

                acc
            end
          else
            acc
          end
        end)

      {:error, _reason} ->
        %{}
    end
  end
end
