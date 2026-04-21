defmodule Eclipse.Plugin do
  @moduledoc """
  Behaviour and `use` macro for Eclipse plugins.

  Every plugin module starts with `use Eclipse.Plugin, name: :my_plugin, deps: [...]`.
  This injects `use GenServer`, `@behaviour Eclipse.Plugin`, a default `init/1`,
  default no-op data callbacks, and GenServer wiring for connection lifecycle events.

  ## Required callbacks

  - `eclipse_init/1` — initialize plugin state. Returns `{:ok, state}` or `{:stop, reason}`.
    The default implementation returns `{:ok, %{__eclipse__: %{name: name, deps: deps}}}`.
    Plugin authors may override to add their own state keys:

      ```elixir
      @impl Eclipse.Plugin
      def eclipse_init(_opts) do
        {:ok, %{__eclipse__: %{name: :my_plugin, deps: []}, my_state: initial_value}}
      end
      ```

  - `start_link/1` — start the plugin as a named GenServer registered in `Eclipse.PluginRegistry`.
  - `terminate/2` — cleanup on shutdown (GenServer callback). Default calls `handle_disconnected/1`
    then logs. Plugin authors override with `@impl GenServer`.

  ## Optional callbacks (all have default no-op implementations)

  - `handle_server_line/2` — called for each line received from the MUD server.
  - `handle_client_command/2` — called for each command received from the client.
  - `handle_gmcp/3` — called for each GMCP message received from the server.
  - `handle_event/2` — called for arbitrary events dispatched via PluginManager.
  - `handle_connected/2` — called when a new connection is established.
    Default: resets plugin state to `eclipse_init/1` result (D-05).
    Override to retain state across reconnects (e.g., mapper with room graph).
  - `handle_disconnected/1` — called when the connection drops. Default: no-op.

  ## Framework messages

  The framework delivers lifecycle events via `handle_info/2` (not `handle_cast/2`):
  - `{:__eclipse_connected__, connection_pid}` — triggers `handle_connected/2`
  - `:__eclipse_disconnected__` — triggers `handle_disconnected/1`

  Plugin authors MUST NOT override `handle_info/2` — the framework uses it exclusively
  for lifecycle routing. To handle custom messages (e.g., `Process.send_after` timers),
  override `handle_custom_message/2` instead. The catch-all `handle_info/2` clause
  delegates all unmatched messages to `handle_custom_message/2`.
  """

  # ---------------------------------------------------------------------------
  # Required callbacks
  # ---------------------------------------------------------------------------

  @doc """
  Initialize plugin state. Returns `{:ok, state}` or `{:stop, reason}`.

  Plugin authors override `eclipse_init/1` (not GenServer's `init/1`).
  The framework's injected `init/1` calls `eclipse_init/1` then schedules
  Registry registration via `handle_continue`.
  """
  @callback eclipse_init(opts :: keyword()) :: {:ok, state :: map()} | {:stop, reason :: term()}
  @callback start_link(opts :: keyword()) :: GenServer.on_start()

  # ---------------------------------------------------------------------------
  # Optional data-handling callbacks (Phase 5 will tighten return types)
  # ---------------------------------------------------------------------------

  @callback handle_server_line(line :: binary(), state :: map()) :: {:ok, map()}
  @callback handle_client_command(command :: binary(), state :: map()) :: {:ok, map()}
  @callback handle_gmcp(package :: binary(), body :: map(), state :: map()) :: {:ok, map()}
  @callback handle_event(event :: term(), state :: map()) :: {:ok, map()}

  # ---------------------------------------------------------------------------
  # Optional connection lifecycle callbacks
  # ---------------------------------------------------------------------------

  @callback handle_connected(connection :: pid(), state :: map()) :: {:ok, map()}
  @callback handle_disconnected(state :: map()) :: {:ok, map()}

  @doc """
  Handle custom (non-framework) messages sent to the plugin process.

  Override this callback to process `Process.send_after/3` timer messages or any
  other messages sent directly to the plugin pid. The framework's `handle_info/2`
  is not overridable — this callback is the safe extension point.

  Default implementation logs a warning and returns state unchanged.
  """
  @callback handle_custom_message(msg :: term(), state :: map()) :: {:ok, map()}

  @optional_callbacks [
    handle_server_line: 2,
    handle_client_command: 2,
    handle_gmcp: 3,
    handle_event: 2,
    handle_connected: 2,
    handle_disconnected: 1,
    handle_custom_message: 2
  ]

  # ---------------------------------------------------------------------------
  # `use Eclipse.Plugin` macro
  # ---------------------------------------------------------------------------

  defmacro __using__(opts) do
    quote do
      use GenServer
      @behaviour Eclipse.Plugin

      require Logger

      @eclipse_name Keyword.get(unquote(opts), :name) || __MODULE__
      @eclipse_deps Keyword.get(unquote(opts), :deps, [])

      # ------------------------------------------------------------------
      # __eclipse_deps__/0 — called by PluginManager before starting the
      # process to inspect declared dependencies without instantiating it.
      # ------------------------------------------------------------------

      def __eclipse_deps__, do: @eclipse_deps

      # ------------------------------------------------------------------
      # __eclipse_table__/0 — injected ETS table name for this plugin (D-11).
      # Returns a stable atom derived from the module name:
      #   Eclipse.Mapper -> :eclipse_mapper
      #   Eclipse.Triage -> :eclipse_triage
      # String.to_atom/1 is safe here — input is the module name (compile-time
      # bounded set), not arbitrary user input.
      # ------------------------------------------------------------------

      def __eclipse_table__ do
        ("eclipse_" <> Eclipse.Config.module_to_config_key(__MODULE__))
        |> String.to_atom()
      end

      # ------------------------------------------------------------------
      # create_plugin_table/0 — framework helper for ETS-using plugins.
      # Creates the plugin's named ETS table with PluginManager automatically
      # set as heir, so the table survives plugin crashes without data loss.
      # Plugin authors call this in eclipse_init/1 instead of raw :ets.new/2.
      # If PluginManager is not running (e.g., unit tests), no heir is set.
      # ------------------------------------------------------------------

      def create_plugin_table do
        table = __eclipse_table__()

        case :ets.whereis(table) do
          :undefined -> :ok
          tid -> :ets.delete(tid)
        end

        base_opts = [:named_table, :public, :set, {:read_concurrency, true}]

        opts =
          case Process.whereis(Eclipse.PluginManager) do
            nil -> base_opts
            pm_pid -> [{:heir, pm_pid, nil} | base_opts]
          end

        :ets.new(table, opts)
        :ok
      end

      # ------------------------------------------------------------------
      # __eclipse_config__/0 — returns the plugin's NimbleOptions schema keyword list.
      # Default returns []. Plugin authors who need configurable options define:
      #   @eclipse_config [mount: [type: :atom, default: :horse], ...]
      #   def __eclipse_config__, do: @eclipse_config
      # The @eclipse_config attribute is captured at compile time in the plugin module.
      # Module.get_attribute/2 cannot be used here because the macro default runs at runtime
      # on an already-compiled module — it would raise ArgumentError. Plugin authors must
      # explicitly define __eclipse_config__/0 to return @eclipse_config (see WithConfig).
      # ------------------------------------------------------------------

      def __eclipse_config__, do: []

      # ------------------------------------------------------------------
      # start_link/1 — register via Eclipse.PluginRegistry on start
      # ------------------------------------------------------------------

      @impl Eclipse.Plugin
      def start_link(opts) do
        # Do NOT pass a :name option here. :via with {:via, Registry, ...} requires a
        # :unique registry, but Eclipse.PluginRegistry uses :duplicate keys (for
        # crash-restart safety — RESEARCH.md Pitfall 2). Registration is done
        # explicitly in handle_continue(:__eclipse_register__) after init/1 completes.
        GenServer.start_link(__MODULE__, opts)
      end

      # ------------------------------------------------------------------
      # Framework GenServer.init/1 — NOT overridable.
      # Calls eclipse_init/1 (which IS overridable) then schedules Registry
      # registration via handle_continue so it runs after init/1 returns.
      # ------------------------------------------------------------------

      @spec __eclipse_call_init__(keyword()) :: {:ok, map()} | {:stop, term()}
      defp __eclipse_call_init__(opts), do: apply(__MODULE__, :eclipse_init, [opts])

      @impl GenServer
      def init(opts) do
        case __eclipse_call_init__(opts) do
          {:ok, state} ->
            state = Map.update(state, :__eclipse__, %{opts: opts}, &Map.put(&1, :opts, opts))
            {:ok, state, {:continue, :__eclipse_register__}}

          {:stop, reason} ->
            {:stop, reason}
        end
      end

      # ------------------------------------------------------------------
      # Eclipse.Plugin eclipse_init/1 callback — the overridable user-facing init.
      # Default builds __eclipse__ metadata state. The @spec ensures the type
      # checker treats both return branches in init/1 as reachable.
      # ------------------------------------------------------------------

      @spec eclipse_init(keyword()) :: {:ok, map()} | {:stop, term()}
      @impl Eclipse.Plugin
      def eclipse_init(_opts) do
        meta = %{name: @eclipse_name, deps: @eclipse_deps}
        {:ok, %{__eclipse__: meta}}
      end

      # ------------------------------------------------------------------
      # Non-overridable framework handle_continue — registers in Registry.
      # Always runs after init/1 (both default and plugin-overridden).
      # Guard allows direct eclipse_init/1 calls in unit tests without Registry.
      # ------------------------------------------------------------------

      @impl GenServer
      def handle_continue(:__eclipse_register__, state) do
        if Process.whereis(Eclipse.PluginRegistry) do
          Registry.register(Eclipse.PluginRegistry, __MODULE__, __MODULE__)
        end

        {:noreply, state}
      end

      # ------------------------------------------------------------------
      # terminate/2 — calls handle_disconnected/1 then logs shutdown.
      # This is a GenServer callback (not Eclipse.Plugin) — override with
      # @impl GenServer if needed.
      # ------------------------------------------------------------------

      @impl GenServer
      def terminate(reason, state) do
        handle_disconnected(state)
        Logger.info("Eclipse: #{__MODULE__} terminating — #{inspect(reason)}")
        :ok
      end

      # ------------------------------------------------------------------
      # Default no-op data callbacks — plugin authors override only what they need.
      # ------------------------------------------------------------------

      @impl Eclipse.Plugin
      def handle_server_line(_line, state), do: {:ok, state}

      @impl Eclipse.Plugin
      def handle_client_command(_cmd, state), do: {:ok, state}

      @impl Eclipse.Plugin
      def handle_gmcp(_pkg, _body, state), do: {:ok, state}

      @impl Eclipse.Plugin
      def handle_event(_event, state), do: {:ok, state}

      # ------------------------------------------------------------------
      # Default connection lifecycle callbacks
      # ------------------------------------------------------------------

      @impl Eclipse.Plugin
      def handle_connected(_conn_pid, state) do
        opts = get_in(state, [:__eclipse__, :opts]) || []

        case eclipse_init(opts) do
          {:ok, fresh_state} ->
            fresh_state =
              Map.update(fresh_state, :__eclipse__, %{opts: opts}, &Map.put(&1, :opts, opts))

            # Preserve :config across reconnect if state has a :config key (D-13).
            if Map.has_key?(state, :config) do
              {:ok, %{fresh_state | config: state.config}}
            else
              {:ok, fresh_state}
            end

          other ->
            Logger.warning(
              "#{__MODULE__}: eclipse_init/1 returned #{inspect(other)} on reconnect — retaining existing state"
            )

            {:ok, state}
        end
      end

      @impl Eclipse.Plugin
      def handle_disconnected(state), do: {:ok, state}

      # ------------------------------------------------------------------
      # Framework message routing via handle_info/2.
      # Using handle_info (not handle_cast) is the Elixir convention for
      # unsolicited system messages — prevents collision with plugin-defined
      # handle_cast clauses (RESEARCH.md Pitfall 4).
      # ------------------------------------------------------------------

      @impl GenServer
      def handle_info({:__eclipse_connected__, conn_pid}, state) do
        {:ok, new_state} = handle_connected(conn_pid, state)
        {:noreply, new_state}
      end

      @impl GenServer
      def handle_info(:__eclipse_disconnected__, state) do
        {:ok, new_state} = handle_disconnected(state)
        {:noreply, new_state}
      end

      @impl GenServer
      def handle_info({:__eclipse_client_command__, command}, state) do
        {:ok, new_state} = handle_client_command(command, state)
        {:noreply, new_state}
      end

      @impl GenServer
      def handle_info(msg, state) do
        {:ok, new_state} = handle_custom_message(msg, state)
        {:noreply, new_state}
      end

      # ------------------------------------------------------------------
      # handle_custom_message/2 — plugin hook for custom timer/process messages.
      # Override this (not handle_info/2) to handle messages like Process.send_after
      # without risking accidental shadowing of framework lifecycle clauses.
      # Default: logs unhandled messages and returns state unchanged.
      # ------------------------------------------------------------------

      @impl Eclipse.Plugin
      def handle_custom_message(msg, state) do
        Logger.warning("#{__MODULE__}: unhandled message: #{inspect(msg)}")
        {:ok, state}
      end

      # ------------------------------------------------------------------
      # defoverridable — plugin-overridable functions.
      # NOTE: GenServer.init/1 and handle_continue/2 are NOT listed here —
      # they are framework internals. Plugins override eclipse_init/1 instead.
      # handle_info/2 is intentionally NOT overridable — plugins override
      # handle_custom_message/2 instead to prevent accidental shadowing of
      # framework lifecycle messages (:__eclipse_connected__, etc.).
      # ------------------------------------------------------------------

      defoverridable eclipse_init: 1,
                     terminate: 2,
                     handle_server_line: 2,
                     handle_client_command: 2,
                     handle_gmcp: 3,
                     handle_event: 2,
                     handle_connected: 2,
                     handle_disconnected: 1,
                     handle_custom_message: 2,
                     __eclipse_config__: 0,
                     __eclipse_table__: 0
    end
  end
end
