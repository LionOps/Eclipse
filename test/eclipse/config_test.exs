defmodule Eclipse.ConfigTest do
  use ExUnit.Case, async: true

  @moduletag :unit
  @moduletag :plg04
  @moduletag :plg05
  @moduletag :per01
  @moduletag :per02

  alias Eclipse.TestPlugin.WithConfig

  describe "load_profile/1" do
    # Read-only against test fixture profiles/aetolia/profile.toml — safe for async
    test "loads aetolia profile with server config" do
      assert {:ok, profile} = Eclipse.Config.load_profile("aetolia")
      assert profile["server"]["host"] == "aetolia.com"
      assert profile["server"]["port"] == 23
      assert profile["listen_port"] == 7777
    end

    test "loads aetolia profile with plugins autoload list" do
      assert {:ok, profile} = Eclipse.Config.load_profile("aetolia")
      assert is_list(profile["plugins"]["autoload"])
    end

    test "returns {:error, _} for nonexistent profile" do
      assert {:error, _reason} = Eclipse.Config.load_profile("nonexistent_profile_xyz")
    end
  end

  describe "load_plugin_configs/1" do
    test "returns map of plugin stem to config map" do
      result = Eclipse.Config.load_plugin_configs("aetolia")
      assert is_map(result)
      assert Map.has_key?(result, "triage")
      assert is_map(result["triage"])
    end

    test "triage config has expected keys" do
      result = Eclipse.Config.load_plugin_configs("aetolia")
      assert result["triage"]["mount"] == "horse"
      assert result["triage"]["hp_threshold"] == 85
    end

    test "returns empty map when config dir missing" do
      result = Eclipse.Config.load_plugin_configs("nonexistent_profile_xyz")
      assert result == %{}
    end
  end

  describe "load_plugin_state/1" do
    test "returns empty map when state dir missing" do
      assert Eclipse.Config.load_plugin_state("nonexistent_profile_xyz") == %{}
    end

    test "loads state files written by persist/3" do
      profile_name = "test_state_#{:erlang.unique_integer([:positive])}"
      config_dir = Path.join([Eclipse.Config.profiles_dir(), profile_name, "config"])
      on_exit(fn -> File.rm_rf!(Path.join([Eclipse.Config.profiles_dir(), profile_name])) end)

      File.mkdir_p!(config_dir)
      File.write!(Path.join(config_dir, "triage.state.toml"), "mount = \"donkey\"\n")

      result = Eclipse.Config.load_plugin_state(profile_name)
      assert result["triage"]["mount"] == "donkey"
    end
  end

  describe "build_plugin_opts/2" do
    test "returns schema defaults when no overrides" do
      opts = Eclipse.Config.build_plugin_opts(WithConfig, %{})
      assert opts[:mount] == :horse
      assert opts[:hp_threshold] == 80
    end

    test "merges string-keyed TOML overrides (safe atomization)" do
      opts =
        Eclipse.Config.build_plugin_opts(WithConfig, %{"mount" => :donkey, "hp_threshold" => 90})

      assert opts[:mount] == :donkey
      assert opts[:hp_threshold] == 90
    end

    test "drops unknown TOML keys (safe atomization guard)" do
      opts =
        Eclipse.Config.build_plugin_opts(WithConfig, %{
          "mount" => :horse,
          "unknown_key" => "ignored"
        })

      assert opts[:mount] == :horse
      refute Keyword.has_key?(opts, :unknown_key)
    end

    test "returns [] for plugin with no @eclipse_config" do
      opts = Eclipse.Config.build_plugin_opts(Eclipse.TestPlugin.A, %{})
      assert opts == []
    end
  end

  describe "persist/3" do
    setup do
      plugin_name = "test_persist_#{:erlang.unique_integer([:positive])}"

      path =
        Path.join([
          Eclipse.Config.profiles_dir(),
          "aetolia",
          "config",
          "#{plugin_name}.state.toml"
        ])

      on_exit(fn -> File.rm(path) end)
      %{plugin_name: plugin_name, expected_path: path}
    end

    test "writes state map as TOML to config/ dir as <plugin>.state.toml", %{
      plugin_name: plugin_name,
      expected_path: path
    } do
      assert :ok = Eclipse.Config.persist("aetolia", plugin_name, %{"mount" => "horse"})
      assert File.exists?(path)
      {:ok, contents} = File.read(path)
      assert contents =~ "mount"
    end

    test "creates config dir if missing" do
      plugin_name = "test_mkdir_#{:erlang.unique_integer([:positive])}"

      path =
        Path.join([
          Eclipse.Config.profiles_dir(),
          "aetolia",
          "config",
          "#{plugin_name}.state.toml"
        ])

      on_exit(fn -> File.rm(path) end)
      assert :ok = Eclipse.Config.persist("aetolia", plugin_name, %{"key" => "value"})
      assert File.exists?(path)
    end

    test "does not overwrite user config file", %{plugin_name: plugin_name} do
      Eclipse.Config.persist("aetolia", plugin_name, %{"mount" => "horse"})

      user_config_path =
        Path.join([Eclipse.Config.profiles_dir(), "aetolia", "config", "#{plugin_name}.toml"])

      refute File.exists?(user_config_path)
    end
  end

  describe "persist/3 value encoding" do
    setup do
      plugin_name = "test_encode_#{:erlang.unique_integer([:positive])}"

      path =
        Path.join([
          Eclipse.Config.profiles_dir(),
          "aetolia",
          "config",
          "#{plugin_name}.state.toml"
        ])

      on_exit(fn -> File.rm(path) end)
      %{plugin_name: plugin_name, path: path}
    end

    test "encodes integer values", %{plugin_name: plugin_name, path: path} do
      assert :ok = Eclipse.Config.persist("aetolia", plugin_name, %{"threshold" => 42})
      {:ok, contents} = File.read(path)
      assert contents =~ "42"
    end

    test "encodes float values", %{plugin_name: plugin_name, path: path} do
      assert :ok = Eclipse.Config.persist("aetolia", plugin_name, %{"ratio" => 1.5})
      {:ok, contents} = File.read(path)
      assert contents =~ "1.5"
    end

    test "encodes boolean values", %{plugin_name: plugin_name, path: path} do
      assert :ok = Eclipse.Config.persist("aetolia", plugin_name, %{"enabled" => true})
      {:ok, contents} = File.read(path)
      assert contents =~ "true"
    end

    test "encodes atom values", %{plugin_name: plugin_name, path: path} do
      assert :ok = Eclipse.Config.persist("aetolia", plugin_name, %{"mode" => :auto})
      {:ok, contents} = File.read(path)
      assert contents =~ "auto"
    end
  end

  describe "persist/3 path validation" do
    test "raises ArgumentError for plugin_name with path traversal" do
      assert_raise ArgumentError, ~r/invalid plugin_name/, fn ->
        Eclipse.Config.persist("aetolia", "../../evil", %{})
      end
    end

    test "raises ArgumentError for plugin_name with leading dot" do
      assert_raise ArgumentError, ~r/invalid plugin_name/, fn ->
        Eclipse.Config.persist("aetolia", ".hidden", %{})
      end
    end
  end

  describe "build_plugin_opts/2 safe atomization edge cases" do
    test "drops keys that are not existing atoms (ArgumentError rescue)" do
      opts =
        Eclipse.Config.build_plugin_opts(WithConfig, %{
          "zzz_eclipse_nonexistent_key_88821" => "val"
        })

      assert opts[:mount] == :horse
    end
  end

  describe "load_profile/1 with malformed TOML" do
    setup do
      profile_dir =
        Path.join([
          Eclipse.Config.profiles_dir(),
          "test_malformed_#{:erlang.unique_integer([:positive])}"
        ])

      File.mkdir_p!(profile_dir)
      File.write!(Path.join(profile_dir, "profile.toml"), "invalid = = toml !!")
      on_exit(fn -> File.rm_rf!(profile_dir) end)
      %{profile_name: Path.basename(profile_dir)}
    end

    test "returns {:error, _} for malformed TOML", %{profile_name: profile_name} do
      assert {:error, _} = Eclipse.Config.load_profile(profile_name)
    end
  end

  describe "load_plugin_configs/1 edge cases" do
    test "skips non-.toml files in config dir" do
      json_path =
        Path.join([Eclipse.Config.profiles_dir(), "aetolia", "config", "test_skip.json"])

      File.write!(json_path, "{}")
      on_exit(fn -> File.rm(json_path) end)
      result = Eclipse.Config.load_plugin_configs("aetolia")
      refute Map.has_key?(result, "test_skip")
    end

    test "skips malformed plugin TOML and returns partial results" do
      profile_name = "test_malformed_plugins_#{:erlang.unique_integer([:positive])}"
      config_dir = Path.join([Eclipse.Config.profiles_dir(), profile_name, "config"])
      File.mkdir_p!(config_dir)
      File.write!(Path.join(config_dir, "bad.toml"), "not = = valid toml")
      on_exit(fn -> File.rm_rf!(Path.join([Eclipse.Config.profiles_dir(), profile_name])) end)
      result = Eclipse.Config.load_plugin_configs(profile_name)
      assert result == %{}
    end
  end

  describe "list_profiles/0" do
    test "returns list including aetolia fixture" do
      profiles = Eclipse.Config.list_profiles()
      assert is_list(profiles)
      assert "aetolia" in profiles
    end
  end

  describe "module_to_config_key/1" do
    test "converts Eclipse.Triage to triage" do
      assert Eclipse.Config.module_to_config_key(Eclipse.Triage) == "triage"
    end

    test "converts Eclipse.Ui.Gauges to ui_gauges" do
      assert Eclipse.Config.module_to_config_key(Eclipse.Ui.Gauges) == "ui_gauges"
    end
  end
end
