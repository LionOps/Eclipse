defmodule Eclipse.Middleware do
  @moduledoc """
  Behaviour and `use` macro for middleware plugins (Phase 05.2 — Req. 4).

  Per CONTEXT.md D-01 + D-07: middleware plugins are first-class plugins with a
  distinct contract from reactive plugins. The in-path `process/2` is a pure
  function — no GenServer hop on the hot path. The middleware's GenServer
  (started via the same plugin lifecycle as reactive plugins) exists only for
  rule mutations and lifecycle.

  `process/2` signature: `process(segment, ets_table) :: segment` — pure.
  The chain runner (`Eclipse.Middleware.Chain.run/2`) wraps each call in
  `try/rescue/catch` so a crashing or misbehaving stage does not poison the
  connection process or downstream stages.

  ## `use Eclipse.Middleware` macro options

    * `:name`      — required atom (registry-friendly identifier)
    * `:direction` — required `[:server]`, `[:client]`, or `[:server, :client]`
    * `:priority`  — optional integer, defaults to `100` (lower = earlier)
    * `:deps`      — optional list of dependency modules, defaults to `[]`

  ## Default `__eclipse_table__/0` (REVIEW REVISION — gemini Suggestion 1)

  The macro injects a default `__eclipse_table__/0` returning `nil` so middleware
  that don't own ETS (e.g. a future Logger middleware) compose cleanly with
  `Eclipse.PluginManager.middleware_chain/1`'s `nil`-tolerant table-resolution
  helper landing in Plan 06. Middleware that DO own ETS (e.g. the
  `Eclipse.Middleware.TriggerDispatcher` landing in Plan 05) override
  `__eclipse_table__/0` to return their table atom — `__eclipse_table__/0` is
  in the `defoverridable` list.

  ## Example

      defmodule MyMiddleware do
        use Eclipse.Middleware,
          name: :my_middleware,
          direction: [:server],
          priority: 50

        @impl Eclipse.Middleware
        def process(%Eclipse.Segment{type: :line} = seg, _table) do
          %{seg | raw_text: String.upcase(seg.raw_text)}
        end

        def process(seg, _table), do: seg
      end
  """

  @callback process(segment :: Eclipse.Segment.t(), ets_table :: :ets.tid() | atom() | nil) ::
              Eclipse.Segment.t()

  @callback __eclipse_middleware__() :: %{
              direction: [:server | :client, ...],
              priority: integer(),
              name: atom()
            }

  @callback eclipse_init(opts :: keyword()) :: {:ok, map()} | {:stop, term()}

  defmacro __using__(opts) do
    name = Keyword.fetch!(opts, :name)
    direction = Keyword.fetch!(opts, :direction)
    priority = Keyword.get(opts, :priority, 100)
    deps = Keyword.get(opts, :deps, [])

    quote do
      use GenServer
      @behaviour Eclipse.Middleware
      require Logger

      @middleware_name unquote(name)
      @middleware_deps unquote(deps)
      @middleware_direction unquote(direction)
      @middleware_priority unquote(priority)

      def __eclipse_deps__, do: @middleware_deps

      @impl Eclipse.Middleware
      def __eclipse_middleware__ do
        %{
          direction: @middleware_direction,
          priority: @middleware_priority,
          name: @middleware_name
        }
      end

      # REVIEW REVISION (gemini Suggestion 1): default __eclipse_table__/0 -> nil.
      # Middleware that own ETS (e.g. TriggerDispatcher) override this; middleware
      # that don't (e.g. future Logger) inherit nil. PluginManager.middleware_chain/1
      # in Plan 06 has a nil-tolerant table-resolution helper that handles both.
      # Note: __eclipse_table__/0 is NOT a callback in the Eclipse.Middleware
      # behaviour — it is an injected accessor function with a defoverridable
      # default. Do NOT add `@impl Eclipse.Middleware` to overrides.
      def __eclipse_table__, do: nil

      def start_link(opts) do
        GenServer.start_link(__MODULE__, opts)
      end

      # Mirror Eclipse.Plugin's apply/3 indirection: a plugin author whose
      # eclipse_init/1 statically always returns {:ok, ...} would otherwise
      # produce an "unreachable {:stop, reason} clause" warning here. apply/3
      # erases the return type to term() so both branches stay reachable.
      @spec __eclipse_call_init__(keyword()) :: {:ok, map()} | {:stop, term()}
      defp __eclipse_call_init__(opts), do: apply(__MODULE__, :eclipse_init, [opts])

      @impl GenServer
      def init(opts) do
        case __eclipse_call_init__(opts) do
          {:ok, state} ->
            state = Map.update(state, :__eclipse__, %{opts: opts}, &Map.put(&1, :opts, opts))

            if Process.whereis(Eclipse.PluginRegistry) do
              Registry.register(Eclipse.PluginRegistry, __MODULE__, __MODULE__)
            end

            {:ok, state}

          {:stop, reason} ->
            {:stop, reason}
        end
      end

      @impl Eclipse.Middleware
      def eclipse_init(_opts) do
        meta = %{name: @middleware_name, deps: @middleware_deps}
        {:ok, %{__eclipse__: meta}}
      end

      defoverridable eclipse_init: 1, init: 1, __eclipse_table__: 0, start_link: 1
    end
  end
end
