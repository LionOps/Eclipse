defmodule Eclipse.LifecycleEventsTest do
  @moduledoc """
  Tests for the reserved `:eclipse_*` lifecycle topics.
  One describe block per topic — assertions pin that each event fires
  from its canonical emission site:

    * `:eclipse_plugin_loaded` / `:eclipse_plugin_started` /
      `:eclipse_plugin_stopped` / `:eclipse_plugin_crashed` →
      `Eclipse.PluginManager`
    * `:eclipse_connection_up` / `:eclipse_connection_down` /
      `:eclipse_prompt` → `Eclipse.ConnectionHandler`
    * `:eclipse_plugin_reloaded` → `Eclipse.Reload`

  The plugin-lifecycle and connection-lifecycle describes are active;
  the reload describe carries `@tag :skip` until its planning wave lands.
  """
  use ExUnit.Case, async: false

  alias Eclipse.TestPlugin.{A, Crasher}

  @moduletag :phase_07_wave_0

  setup do
    # Drain any leftover :eclipse_event messages from prior tests in this
    # process before subscribing. assert_receive scopes per-test, but a
    # message-flush keeps mailbox state predictable across describes.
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

    # Wait for Registry cleanup.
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

  describe ":eclipse_plugin_loaded — published from PluginManager on load" do
    @tag :plugin_loaded
    test "PluginManager publishes :eclipse_plugin_loaded after loading a plugin module" do
      Eclipse.Events.subscribe(:eclipse_plugin_loaded)
      assert :ok = Eclipse.PluginManager.load([A])
      assert_receive {:eclipse_event, :eclipse_plugin_loaded, %{module: A}}, 200
    end
  end

  describe ":eclipse_plugin_started — published from PluginManager on supervised start" do
    @tag :plugin_started
    test "PluginManager publishes :eclipse_plugin_started after the GenServer starts" do
      :ok = Eclipse.PluginManager.load([A])

      # Stop A first so we can observe the :eclipse_plugin_started emission
      # from start/1 (load/1 emits :eclipse_plugin_loaded, not :_started).
      :ok = Eclipse.PluginManager.stop(A)

      # Drain start/stop noise; subscribe AFTER cleanup so the started event
      # under test is the only one in the mailbox.
      flush_eclipse_events()
      Eclipse.Events.subscribe(:eclipse_plugin_started)

      assert :ok = Eclipse.PluginManager.start(A)
      assert_receive {:eclipse_event, :eclipse_plugin_started, %{module: A}}, 200
    end
  end

  describe ":eclipse_plugin_stopped — published from PluginManager on stop" do
    @tag :plugin_stopped
    test "PluginManager publishes :eclipse_plugin_stopped after stop_plugin/1" do
      :ok = Eclipse.PluginManager.load([A])

      Eclipse.Events.subscribe(:eclipse_plugin_stopped)

      assert :ok = Eclipse.PluginManager.stop(A)
      assert_receive {:eclipse_event, :eclipse_plugin_stopped, %{module: A}}, 200
    end

    @tag :plugin_stopped
    test "PluginManager publishes :eclipse_plugin_stopped with reason: :unload after unload/1" do
      :ok = Eclipse.PluginManager.load([A])

      Eclipse.Events.subscribe(:eclipse_plugin_stopped)

      assert :ok = Eclipse.PluginManager.unload(A)
      # Subscribers distinguish unload-initiated transitions via the :reason
      # field. The plain stop/1 payload has no :reason key.
      assert_receive {:eclipse_event, :eclipse_plugin_stopped, %{module: A, reason: :unload}},
                     200
    end
  end

  describe ":eclipse_plugin_crashed — published from PluginManager on crash" do
    @tag :plugin_crashed
    test "PluginManager publishes :eclipse_plugin_crashed when check_plugin exhausts retries" do
      # The exhausted-retries branch fires when Registry.lookup returns []
      # AND retries >= 20. Synthesising :check_plugin with retries=20 hits
      # that branch deterministically without needing supervisor max_restarts
      # manipulation (which would race against the suite-wide config).
      Eclipse.Events.subscribe(:eclipse_plugin_crashed)

      send(Process.whereis(Eclipse.PluginManager), {:check_plugin, Crasher, 20})

      assert_receive {:eclipse_event, :eclipse_plugin_crashed,
                      %{module: Crasher, reason: :restart_exhausted}},
                     500
    end
  end

  describe ":eclipse_connection_up — published from ConnectionHandler.init/1" do
    @tag :connection_up
    test "ConnectionHandler publishes :eclipse_connection_up after init/1 completes" do
      # Spin up a mock MUD server on a random port and point the proxy at it,
      # then connect through the proxy listener. The conn handler publishes
      # :eclipse_connection_up just before :gen_server.enter_loop.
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

      Eclipse.Events.subscribe(:eclipse_connection_up)

      proxy_port =
        case :ranch.get_port(Eclipse.Listener) do
          port when is_integer(port) -> port
          _ -> Application.fetch_env!(:eclipse, :listen_port)
        end

      {:ok, client_socket} =
        :gen_tcp.connect({127, 0, 0, 1}, proxy_port, [:binary, {:active, false}])

      {:ok, _mud_conn} = :gen_tcp.accept(mud_listen, 1_000)

      assert_receive {:eclipse_event, :eclipse_connection_up, %{conn_pid: conn_pid}}, 500
      assert is_pid(conn_pid)

      :gen_tcp.close(client_socket)
    end
  end

  describe ":eclipse_connection_down — published from ConnectionHandler.terminate/2" do
    @tag :connection_down
    test "ConnectionHandler publishes :eclipse_connection_down on terminate/2 with reason" do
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

      Eclipse.Events.subscribe(:eclipse_connection_down)

      proxy_port =
        case :ranch.get_port(Eclipse.Listener) do
          port when is_integer(port) -> port
          _ -> Application.fetch_env!(:eclipse, :listen_port)
        end

      {:ok, client_socket} =
        :gen_tcp.connect({127, 0, 0, 1}, proxy_port, [:binary, {:active, false}])

      {:ok, _mud_conn} = :gen_tcp.accept(mud_listen, 1_000)

      # Disconnect → conn handler runs terminate/2 with reason :normal.
      :gen_tcp.close(client_socket)

      assert_receive {:eclipse_event, :eclipse_connection_down,
                      %{conn_pid: conn_pid, reason: reason}},
                     500

      assert is_pid(conn_pid)
      assert reason == :normal
    end
  end

  describe ":eclipse_plugin_reloaded — published from Eclipse.Reload on success" do
    @tag :plugin_reloaded
    test "Eclipse.Reload publishes :eclipse_plugin_reloaded after successful reload (success-only emission)" do
      :ok = Eclipse.PluginManager.load([Eclipse.TestPlugin.Reloadable])

      Eclipse.Events.subscribe(:eclipse_plugin_reloaded)

      assert :ok = Eclipse.Reload.reload(Eclipse.TestPlugin.Reloadable)

      assert_receive {:eclipse_event, :eclipse_plugin_reloaded,
                      %{module: Eclipse.TestPlugin.Reloadable, old_vsn: _, new_vsn: _}},
                     500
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
end
