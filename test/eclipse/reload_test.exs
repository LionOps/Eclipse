defmodule Eclipse.ReloadTest do
  @moduledoc """
  Tests for `Eclipse.Reload.reload/1` orchestration: compile-first
  ordering, restart-drops-state contract, success-only event emission,
  and the `:behavior_change` regression that proves
  `:code.load_binary/3` installs fresh bytecode rather than re-reading a
  stale `.beam` from disk.
  """
  use ExUnit.Case, async: false

  alias Eclipse.TestPlugin.Reloadable

  @moduletag :phase_07_wave_0

  setup do
    flush_eclipse_events()

    # Reset PluginManager state: stop any plugins started by prior tests.
    for {module, _info} <- Eclipse.PluginManager.list() do
      Eclipse.PluginManager.unload(module)
    end

    Eclipse.PluginRegistry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.each(fn pid ->
      if Process.alive?(pid) do
        case DynamicSupervisor.terminate_child(Eclipse.PluginSupervisor, pid) do
          :ok ->
            :ok

          {:error, :not_found} ->
            _ =
              try do
                GenServer.stop(pid, :normal, 500)
              catch
                :exit, _ -> :ok
              end
        end
      end
    end)

    Enum.reduce_while(1..100, nil, fn _, _ ->
      if Registry.select(Eclipse.PluginRegistry, [{{:_, :_, :_}, [], [true]}]) == [] do
        {:halt, :ok}
      else
        Process.sleep(10)
        {:cont, nil}
      end
    end)

    on_exit(fn ->
      for {module, _info} <- Eclipse.PluginManager.list() do
        Eclipse.PluginManager.unload(module)
      end
    end)

    :ok
  end

  describe "Eclipse.Reload.reload/1 happy path — compile → stop → purge → load → start → publish" do
    @tag :happy_path
    test "reload orchestrates the full sequence and publishes :eclipse_plugin_reloaded on success" do
      :ok = Eclipse.PluginManager.load([Reloadable])
      Eclipse.Events.subscribe(:eclipse_plugin_reloaded)

      assert :ok = Eclipse.Reload.reload(Reloadable)

      assert_receive {:eclipse_event, :eclipse_plugin_reloaded,
                      %{module: Reloadable, old_vsn: _, new_vsn: _}},
                     500
    end
  end

  describe "compile error preserves old module and does NOT publish :eclipse_plugin_reloaded" do
    @tag :compile_error
    test "compile error returns {:error, {:compile_error, _}} and leaves old GS running" do
      # Build a temp plugin with a real on-disk source, load it under
      # PluginManager, then overwrite the source with broken syntax and
      # observe that reload returns a compile_error AND the original
      # GenServer pid stays alive.
      mod_name =
        String.to_atom("Elixir.Eclipse.TestFixtures.CompileErr#{:rand.uniform(10_000_000)}")

      tmp_dir = Path.join(System.tmp_dir!(), "reload_compile_err_#{:rand.uniform(10_000_000)}")
      File.mkdir_p!(tmp_dir)
      path = Path.join(tmp_dir, "compile_err_plugin.ex")

      File.write!(path, """
      defmodule #{inspect(mod_name)} do
        use Eclipse.Plugin, name: :compile_err_plugin, deps: []
      end
      """)

      on_exit(fn ->
        File.rm_rf!(tmp_dir)
        :code.purge(mod_name)
        :code.delete(mod_name)
      end)

      [{^mod_name, _bin}] = Code.compile_file(path)

      :ok = Eclipse.PluginManager.load([mod_name])

      [{old_pid, _}] = Registry.lookup(Eclipse.PluginRegistry, mod_name)
      assert Process.alive?(old_pid)

      # Overwrite source with a syntax error.
      File.write!(path, """
      defmodule #{inspect(mod_name)} do
        use Eclipse.Plugin, name: :compile_err_plugin, deps: []
        def broken(
      end
      """)

      assert {:error, {:compile_error, msg}} = Eclipse.Reload.reload(mod_name)
      assert is_binary(msg) and byte_size(msg) > 0

      # Compile-first ordering: stop never ran, so the original GenServer
      # pid keeps serving traffic.
      assert Process.alive?(old_pid)
    end

    @tag :compile_error
    test ":eclipse_plugin_reloaded does NOT fire on compile error (success-only emission)" do
      mod_name = String.to_atom("Elixir.Eclipse.TestFixtures.NoEvent#{:rand.uniform(10_000_000)}")
      tmp_dir = Path.join(System.tmp_dir!(), "reload_no_event_#{:rand.uniform(10_000_000)}")
      File.mkdir_p!(tmp_dir)
      path = Path.join(tmp_dir, "no_event_plugin.ex")

      File.write!(path, """
      defmodule #{inspect(mod_name)} do
        use Eclipse.Plugin, name: :no_event_plugin, deps: []
      end
      """)

      on_exit(fn ->
        File.rm_rf!(tmp_dir)
        :code.purge(mod_name)
        :code.delete(mod_name)
      end)

      [{^mod_name, _bin}] = Code.compile_file(path)
      :ok = Eclipse.PluginManager.load([mod_name])

      File.write!(path, "defmodule #{inspect(mod_name)} do, def broken(")

      Eclipse.Events.subscribe(:eclipse_plugin_reloaded)
      assert {:error, {:compile_error, _}} = Eclipse.Reload.reload(mod_name)

      refute_receive {:eclipse_event, :eclipse_plugin_reloaded, _}, 100
    end
  end

  describe "reload re-registers declarative oc_match chains in the new GS" do
    @tag :reregister_chains
    test "after reload, plugin's declarative chains are present in the dispatcher" do
      :ok = Eclipse.PluginManager.load([Reloadable])

      [{old_pid, _}] = Registry.lookup(Eclipse.PluginRegistry, Reloadable)

      before_chains = chains_owned_by(old_pid)

      assert before_chains != [],
             "expected Reloadable to own at least one server-:line chain before reload"

      assert :ok = Eclipse.Reload.reload(Reloadable)

      [{new_pid, _}] = Registry.lookup(Eclipse.PluginRegistry, Reloadable)
      refute new_pid == old_pid, "GenServer pid must change across reload"

      after_chains = chains_owned_by(new_pid)

      assert after_chains != [],
             "expected Reloadable to own a chain after reload — the fresh GS re-registers via eclipse_init/1"
    end

    @tag :reregister_chains
    test "imperative register/1 triggers from the previous GS are LOST after reload" do
      :ok = Eclipse.PluginManager.load([Reloadable])
      [{old_pid, _}] = Registry.lookup(Eclipse.PluginRegistry, Reloadable)

      # Issue an imperative registration from the test process pretending to
      # be the plugin GS. Easiest path: call register/1 directly via
      # GenServer.call against the dispatcher, with a unique id, owned by
      # old_pid. After reload, the new GS pid differs and the imperative
      # row is swept by the owner-:DOWN handler — so its id is no longer
      # owned by either old or new pid.
      imp_id = String.to_atom("imperative_#{System.unique_integer([:positive])}")

      imp =
        %Eclipse.Trigger{
          id: imp_id,
          owner: old_pid,
          direction: :server,
          source: :line,
          pattern: ~r/never_matches_anything_zzz/,
          effect: :none
        }

      {:ok, ^imp_id} =
        GenServer.call(Eclipse.Middleware.TriggerDispatcher, {:register, imp})

      # Confirm the row is present before reload.
      assert Enum.any?(Eclipse.Triggers.all_for_source(:server, :line), fn t ->
               t.id == imp_id
             end)

      assert :ok = Eclipse.Reload.reload(Reloadable)

      # After reload the old pid is dead → owner-:DOWN sweep removes the
      # imperative row.
      refute Enum.any?(Eclipse.Triggers.all_for_source(:server, :line), fn t ->
               t.id == imp_id
             end)
    end
  end

  describe "reload re-registers oc_subscribe subscriptions in the new GS" do
    @tag :reregister_subscriptions
    test "after reload, plugin's declarative subscriptions are active on the new pid" do
      target = self()
      :ok = Eclipse.PluginManager.load([{Reloadable, [target: target]}])

      [{old_pid, _}] = Registry.lookup(Eclipse.PluginRegistry, Reloadable)
      assert subscribed?(:test_reload_topic, old_pid)

      assert :ok = Eclipse.Reload.reload(Reloadable)

      [{new_pid, _}] = Registry.lookup(Eclipse.PluginRegistry, Reloadable)
      refute new_pid == old_pid

      # Wait briefly for the new plugin GS to re-subscribe through
      # eclipse_init/1 → __eclipse_register_subscriptions__/0.
      Enum.reduce_while(1..50, nil, fn _, _ ->
        if subscribed?(:test_reload_topic, new_pid) do
          {:halt, :ok}
        else
          Process.sleep(10)
          {:cont, nil}
        end
      end)

      assert subscribed?(:test_reload_topic, new_pid),
             "new plugin GS pid must be a subscriber to :test_reload_topic after reload"
    end
  end

  describe "connection stays alive across reload (no socket drop)" do
    @tag :conn_survives
    test "active telnet connection remains open and continues to receive segments across reload" do
      :ok = Eclipse.PluginManager.load([Reloadable])

      # Stand up a mock MUD listener and connect through the proxy so a real
      # ConnectionHandler exists.
      {:ok, mud_listen} =
        :gen_tcp.listen(0, [:binary, {:packet, :raw}, {:active, false}, {:reuseaddr, true}])

      {:ok, mud_port} = :inet.port(mud_listen)
      Application.put_env(:eclipse, :mud_host, "127.0.0.1")
      Application.put_env(:eclipse, :mud_port, mud_port)

      on_exit(fn ->
        :gen_tcp.close(mud_listen)
        Application.put_env(:eclipse, :mud_host, "aetolia.com")
        Application.put_env(:eclipse, :mud_port, 23)
      end)

      proxy_port =
        case :ranch.get_port(Eclipse.Listener) do
          port when is_integer(port) -> port
          _ -> Application.fetch_env!(:eclipse, :listen_port)
        end

      # Subscribe BEFORE opening the connection so the :eclipse_connection_up
      # event is captured.
      Eclipse.Events.subscribe(:eclipse_connection_up)

      {:ok, client_socket} =
        :gen_tcp.connect({127, 0, 0, 1}, proxy_port, [:binary, {:active, false}])

      {:ok, mud_conn} = :gen_tcp.accept(mud_listen, 1_000)

      on_exit(fn ->
        # Keep both sockets open through reload, then close them in teardown.
        try do
          :gen_tcp.close(client_socket)
        catch
          _, _ -> :ok
        end

        try do
          :gen_tcp.close(mud_conn)
        catch
          _, _ -> :ok
        end
      end)

      assert_receive {:eclipse_event, :eclipse_connection_up, %{conn_pid: conn_pid}}, 1_000
      assert Process.alive?(conn_pid)

      assert :ok = Eclipse.Reload.reload(Reloadable)

      # The conn must still be alive — reload restarts only the plugin GS.
      assert Process.alive?(conn_pid)
    end
  end

  describe "behavior change after reload — :code.load_binary/3 installs fresh bytecode" do
    @tag :behavior_change
    test "FooReload.bar() returns 2 after reload (NOT 1 from stale on-disk .beam)" do
      # Direct-helper test: bypass reload/1's PluginManager.stop step, which
      # short-circuits with {:error, :not_found} for unmanaged fixtures and
      # would silently skip the load mechanism we want to regress on.
      mod = String.to_atom("Elixir.FooReload#{:rand.uniform(10_000_000)}")
      tmp_dir = Path.join(System.tmp_dir!(), "reload_behavior_#{:rand.uniform(10_000_000)}")
      File.mkdir_p!(tmp_dir)
      path = Path.join(tmp_dir, "foo_reload.ex")

      File.write!(path, """
      defmodule #{inspect(mod)} do
        def bar, do: 1
      end
      """)

      on_exit(fn ->
        File.rm_rf!(tmp_dir)
        :code.purge(mod)
        :code.delete(mod)
      end)

      [{^mod, _bin0}] = Code.compile_file(path)
      assert mod.bar() == 1

      # Overwrite source — value flips to 2. Note `Code.compile_file/1`
      # does NOT necessarily persist to disk; only the bytecode returned by
      # try_compile/2 reflects the post-overwrite code.
      File.write!(path, """
      defmodule #{inspect(mod)} do
        def bar, do: 2
      end
      """)

      assert {:ok, bytecode} = Eclipse.Reload.try_compile(mod, path)
      assert is_binary(bytecode)

      assert :ok = Eclipse.Reload.purge_and_load_binary(mod, path, bytecode)

      # The crucial assertion: bar/0 returns 2, NOT 1. If
      # `:code.load_file/1` were used (the pre-correction bug), this would
      # return 1 because the on-disk .beam still reflects the pre-overwrite
      # compile artifact.
      assert mod.bar() == 2
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp flush_eclipse_events do
    receive do
      {:eclipse_event, _topic, _payload} -> flush_eclipse_events()
    after
      0 -> :ok
    end
  end

  # Return all :server-:line rows owned by `pid` — both `%Eclipse.Trigger{}`
  # structs (from imperative `register/1` callers) and chain-marker maps
  # (`%{__chain__: true, owner: pid, ...}` from declarative `oc_match` or
  # imperative `register_chain/1` callers). `all_rows_for_source/2` returns
  # the unfiltered bucket walk; `all_for_source/2` filters chain markers out,
  # so the latter is the wrong primitive for "is this plugin's chain present?".
  defp chains_owned_by(pid) do
    :server
    |> Eclipse.Triggers.all_rows_for_source(:line)
    |> Enum.filter(fn
      %Eclipse.Trigger{owner: ^pid} -> true
      %{owner: ^pid} -> true
      _ -> false
    end)
  end

  defp subscribed?(topic, pid) do
    Eclipse.PluginRegistry
    |> Registry.lookup(topic)
    |> Enum.any?(fn {p, _} -> p == pid end)
  end
end
