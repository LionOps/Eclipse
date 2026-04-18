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

  Plugin authors MUST NOT define `handle_info({:__eclipse_connected__, ...}, ...)` or
  `handle_info(:__eclipse_disconnected__, ...)` clauses — these are reserved for framework use.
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

  @optional_callbacks [
    handle_server_line: 2,
    handle_client_command: 2,
    handle_gmcp: 3,
    handle_event: 2,
    handle_connected: 2,
    handle_disconnected: 1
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

      # D-05: default handle_connected resets state to fresh init result, preserving original opts
      @impl Eclipse.Plugin
      def handle_connected(_conn_pid, state) do
        opts = get_in(state, [:__eclipse__, :opts]) || []
        {:ok, fresh_state} = eclipse_init(opts)

        fresh_state =
          Map.update(fresh_state, :__eclipse__, %{opts: opts}, &Map.put(&1, :opts, opts))

        {:ok, fresh_state}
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
      def handle_info(msg, state) do
        Logger.warning("#{__MODULE__}: unhandled handle_info message: #{inspect(msg)}")
        {:noreply, state}
      end

      # ------------------------------------------------------------------
      # defoverridable — plugin-overridable functions.
      # NOTE: GenServer.init/1 and handle_continue/2 are NOT listed here —
      # they are framework internals. Plugins override eclipse_init/1 instead.
      # handle_info/2 is overridable so plugin authors can handle custom
      # messages (e.g., Process.send_after timers) without losing the default
      # logging behaviour.
      # ------------------------------------------------------------------

      defoverridable eclipse_init: 1,
                     terminate: 2,
                     handle_server_line: 2,
                     handle_client_command: 2,
                     handle_gmcp: 3,
                     handle_event: 2,
                     handle_connected: 2,
                     handle_disconnected: 1,
                     handle_info: 2
    end
  end
end
