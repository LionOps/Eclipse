defmodule Eclipse.Events do
  @moduledoc """
  Plugin-author-facing PubSub for cross-plugin coordination.

  `Eclipse.Events` is a pure module wrapper over `Eclipse.EventRegistry`
  (Elixir's `Registry` with `keys: :duplicate`). It exposes three operations:

    * `publish/2` — fan out an envelope to every subscriber of a topic.
    * `subscribe/1` — register the calling process as a topic subscriber.
    * `unsubscribe/1` — drop the calling process's subscription for a topic.

  `Eclipse.Events` uses a DEDICATED `Eclipse.EventRegistry` (not the shared
  `Eclipse.PluginRegistry`). This separation keeps event subscribers out of
  the plugin process registry, so test cleanup and tooling that iterate
  PluginRegistry see only plugin processes, not framework event subscribers
  such as `Eclipse.BT.Loop`.

  ## Envelope shape

  Imperative subscribers receive `{:eclipse_event, topic, payload}` and must
  write a matching `handle_info/2` clause:

      def handle_info({:eclipse_event, :vitals_changed, payload}, state) do
        {:noreply, %{state | hp: payload.hp}}
      end

  Declarative subscribers (via the `oc_subscribe` macro from
  `Eclipse.Plugin`) never see the envelope — the macro unwraps it and
  dispatches to the named handler.

  ## Async fire-and-forget contract

  `publish/2` calls `Registry.dispatch/3`, which fans out the payload via
  `send/2` to each subscriber pid and returns `:ok` immediately. The
  publisher does NOT block on subscriber `handle_info/2` execution. A slow,
  crashed, or dead subscriber CANNOT delay the publisher — `send/2` to any
  pid (alive or dead) never raises.

  This means:

    * A subscriber crash during `handle_info/2` kills that one subscriber
      (standard OTP supervisor behaviour). Other subscribers are unaffected
      — their envelopes have already landed in their mailboxes before the
      crashing subscriber's `handle_info/2` runs.
    * Topics with zero subscribers are a no-op — `publish/2` still returns
      `:ok`.
    * Subscribers are auto-removed when their process dies (`Registry`
      monitors each registered pid).

  ## Atom-only topics (security invariant)

  All three public functions require `is_atom(topic)`. Topics are author-
  declared compile-time atoms; the API never accepts binaries to prevent
  the `String.to_atom/1`-on-untrusted-input class of bugs that grows the
  global atom table without bound.

  ## Reserved framework topics

  Eclipse itself publishes eight lifecycle events under the `:eclipse_*`
  prefix. Plugin authors observe them with the normal `subscribe/1` or
  `oc_subscribe` surface; plugin authors MUST NOT publish to or define
  their own `:eclipse_*` topics (silent collision risk).

  The reserved set, in source order:

    * `:eclipse_plugin_loaded` — emitted by `Eclipse.PluginManager` after
      a successful `load/1`. Payload: `%{module: mod}`.
    * `:eclipse_plugin_started` — emitted after `start/1` brings a
      previously-stopped plugin back up. Payload: `%{module: mod}`.
    * `:eclipse_plugin_stopped` — emitted after `stop/1` or `unload/1`
      cleanly stops a running plugin. Payload: `%{module: mod}` for
      `stop/1`; `%{module: mod, reason: :unload}` for `unload/1` so
      subscribers can distinguish the two transitions.
    * `:eclipse_plugin_crashed` — emitted when a supervised plugin
      terminates abnormally and its restart budget is exhausted. Payload:
      `%{module: mod, reason: term}`.
    * `:eclipse_connection_up` — emitted by `Eclipse.ConnectionHandler`
      after a per-connection process completes init. Payload:
      `%{conn_pid: pid}`.
    * `:eclipse_connection_down` — emitted from `terminate/2` on
      disconnect. Payload: `%{conn_pid: pid, reason: term}`.
    * `:eclipse_plugin_reloaded` — emitted by `Eclipse.Reload` after a
      successful module replacement. Payload: `%{module: mod, old_vsn:
      term, new_vsn: term}`.
    * `:eclipse_prompt` — emitted by `Eclipse.ConnectionHandler` after the
      server-direction chain finishes processing a `%Segment{type: :prompt}`.
      Payload: `%{conn_pid: pid, prompt_text: binary}`.

  Use `reserved_topics/0` for runtime introspection (test fixtures,
  tooling). The list is the canonical source of truth — do not hardcode
  the eight atoms in downstream callers.

  ## Related primitives

  `Eclipse.Events` is the cross-plugin observation layer. It is NOT the
  trigger dispatcher (`Eclipse.Middleware.TriggerDispatcher` runs on the
  segment hot path with ETS-bucketed lookup and per-segment effects) and
  NOT a timer primitive — see `Eclipse.Timers` for caller-scheduled
  one-shot and recurring messages. Chain-cursor timers (used internally by
  long-running trigger chains) are a third, distinct primitive that lives
  inside the trigger dispatcher and is not exposed to plugin authors.
  """

  @reserved_topics [
    :eclipse_plugin_loaded,
    :eclipse_plugin_started,
    :eclipse_plugin_stopped,
    :eclipse_plugin_crashed,
    :eclipse_connection_up,
    :eclipse_connection_down,
    :eclipse_plugin_reloaded,
    :eclipse_prompt
  ]

  @doc """
  Fan out `payload` to every subscriber of `topic`.

  Returns `:ok` immediately. Slow or dead subscribers do not block the
  caller — fanout is async via `send/2`.
  """
  @spec publish(atom(), term()) :: :ok
  def publish(topic, payload) when is_atom(topic) do
    Registry.dispatch(Eclipse.EventRegistry, topic, fn entries ->
      for {pid, _} <- entries, do: send(pid, {:eclipse_event, topic, payload})
    end)

    :ok
  end

  @doc """
  Register the calling process as a subscriber to `topic`.

  Returns `:ok`. Calling `subscribe/1` twice for the same topic from the
  same process registers two entries — the subscriber receives the
  envelope twice per publish. Registry auto-removes entries when the
  subscriber pid dies.
  """
  @spec subscribe(atom()) :: :ok
  def subscribe(topic) when is_atom(topic) do
    Registry.register(Eclipse.EventRegistry, topic, nil)
    :ok
  end

  @doc """
  Remove the calling process's subscription for `topic`.

  Returns `:ok` even when the caller was not subscribed.
  """
  @spec unsubscribe(atom()) :: :ok
  def unsubscribe(topic) when is_atom(topic) do
    Registry.unregister(Eclipse.EventRegistry, topic)
    :ok
  end

  @doc """
  List the eight `:eclipse_*` reserved framework topics, in source order.

  Plugin authors use this for runtime introspection (tooling, dashboards,
  test fixtures). Do not hardcode the atoms in downstream code — read the
  canonical list from here.
  """
  @spec reserved_topics() :: [atom()]
  def reserved_topics, do: @reserved_topics
end
