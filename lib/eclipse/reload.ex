defmodule Eclipse.Reload do
  @moduledoc """
  Synchronous module-replacement orchestration for plugin hot-reload.

  `Eclipse.Reload.reload/1` re-loads a plugin's bytecode from its original
  source file, restarts its GenServer, and publishes `:eclipse_plugin_reloaded`
  on success. The module is pure — no `start_link`, no GenServer, no entry in
  the supervision tree. Callers are either the operator iex shell or the
  `Eclipse.FileWatcher` dev-mode debounce loop.

  ## Orchestration order — compile first

  The sequence is:

      locate_source → module_vsn → try_compile → PluginManager.stop →
      purge_and_load_binary → PluginManager.start → module_vsn (post) →
      publish(:eclipse_plugin_reloaded, ...) → Logger.info → :ok

  Compile-first ordering gives graceful rollback. A syntax error during
  `try_compile/2` short-circuits the `with` chain BEFORE `PluginManager.stop/1`
  runs, so the old plugin GenServer keeps serving traffic unchanged. The pre-
  Phase-7 sketch had `stop → reload → start`, which leaves the plugin dead on
  any compile failure; rejecting the bad bytecode up front is strictly safer.

  ## Load mechanism — `:code.load_binary/3` with fresh bytecode

  `purge_and_load_binary/3` uses `:code.load_binary(mod, path_charlist,
  bytecode)` — NOT the disk-reading load form (which would read from
  `:code.get_path` instead of the freshly compiled bytecode).
  `Code.compile_file/1` returns a raw list `[{module, binary}, ...]` and
  does NOT necessarily persist to disk; loading via the disk-reading API
  would pick up the previous compile's stale `.beam`, silently discarding
  the just-compiled bytecode. The mismatch would make `reload/1` appear to
  succeed while the module ran old code. The `:behavior_change` regression
  test in `test/eclipse/reload_test.exs` pins the corrected behaviour.

  ## Five outcomes

    * `:ok` — full success: compiled, stopped, loaded, started, published, logged.
    * `{:error, :source_path_unknown}` — `module_info(:compile)[:source]` is
      nil; the module was loaded from a binary blob with no on-disk source.
    * `{:error, {:compile_error, message}}` — `Code.compile_file/1` raised
      `CompileError`, `SyntaxError`, `TokenMissingError`, or `File.Error`
      (source file moved between original compile and reload). Old plugin
      keeps running; `:eclipse_plugin_reloaded` does NOT fire.
    * `{:error, {:load_failed, reason}}` — `:code.load_binary/3` rejected the
      bytecode (e.g. module name mismatch). Plugin is stopped; bytecode is not
      installed; operator must explicitly restart.
    * `{:error, {:start_failed, reason}}` — `PluginManager.start/1` failed
      after the new bytecode loaded. Plugin is stopped with new bytecode in
      memory; `:eclipse_plugin_reloaded` does NOT fire.

  ## Restart-drops-state contract

  The fresh GenServer re-runs `eclipse_init/1`. Declarative `oc_match` chains
  and `oc_subscribe` subscriptions re-register naturally because both wires
  thread through `eclipse_init/1`. Imperative `Eclipse.Triggers.register/1`
  and `Eclipse.Events.subscribe/1` calls from the previous GenServer are LOST
  — the restart-drops-state model means each reload starts clean. Plugins
  that depend on imperative registration must re-apply it from
  `eclipse_init/1`.

  ## Success-only event emission

  `:eclipse_plugin_reloaded` fires exactly once per successful reload, with
  payload `%{module: mod, old_vsn: term, new_vsn: term}`. No failure path
  publishes the event. See `Eclipse.Events.reserved_topics/0` for the full
  set of reserved `:eclipse_*` framework topics.

  ## Logger.info for operator visibility

  The success branch emits one `Logger.info` line AFTER the
  `:eclipse_plugin_reloaded` publish — visible to an operator triggering
  reload from the iex shell. Structured downstream tooling should subscribe
  to `:eclipse_plugin_reloaded` instead; the info-level log is for humans.
  Failure paths log via `Logger.warning` only — no info-level noise on errors.

  ## Connection survival

  Reload restarts only the plugin GenServer. The proxy's per-connection
  process (`Eclipse.ConnectionHandler`) is independent of any one plugin's
  pid and stays alive across reload. The plugin's chains become briefly
  unavailable during the stop→start window; in-flight handler calls finish
  against the old bytecode under the BEAM's two-version contract before the
  old version is purged.

  ## Timer ref invalidation

  Timer refs scheduled by the previous GenServer are dead in the new one.
  Plugins that schedule timers must re-arm them from `eclipse_init/1` after
  reload, the same way they did on first start.
  """

  require Logger

  @doc """
  Reload `plugin_module` from its original source file.

  Returns `:ok` on full success. Returns `{:error, reason}` for any failure;
  see `@moduledoc` for the five outcome shapes. The function is synchronous
  and runs in the caller's process.
  """
  @spec reload(module()) :: :ok | {:error, term()}
  def reload(plugin_module) when is_atom(plugin_module) do
    with {:ok, source_path} <- locate_source(plugin_module),
         {:ok, old_vsn} <- module_vsn(plugin_module),
         {:ok, bytecode} <- try_compile(plugin_module, source_path),
         :ok <- stop_plugin(plugin_module),
         :ok <- purge_and_load_binary(plugin_module, source_path, bytecode),
         :ok <- start_plugin(plugin_module),
         {:ok, new_vsn} <- module_vsn(plugin_module) do
      if Process.whereis(Eclipse.PluginRegistry) do
        Eclipse.Events.publish(:eclipse_plugin_reloaded, %{
          module: plugin_module,
          old_vsn: old_vsn,
          new_vsn: new_vsn
        })
      end

      # One info-level line per successful reload for operator iex
      # visibility. Emitted AFTER the publish so structured subscribers see
      # the event before the human-readable log.
      Logger.info(
        "Eclipse.Reload: reloaded #{inspect(plugin_module)} — " <>
          "old_vsn=#{inspect(old_vsn)} new_vsn=#{inspect(new_vsn)}"
      )

      :ok
    else
      {:error, reason} = err ->
        Logger.warning(
          "Eclipse.Reload: failed to reload #{inspect(plugin_module)} — #{inspect(reason)}"
        )

        err
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers — `try_compile/2` and `purge_and_load_binary/3` are exposed as
  # `@doc false` `def` (not `defp`) so the `:behavior_change` regression test
  # in `test/eclipse/reload_test.exs` can exercise the load mechanism in
  # isolation, without going through `reload/1`'s `PluginManager.stop` step
  # which short-circuits with `{:error, :not_found}` for unmanaged fixture
  # modules. Same convention as `Eclipse.Application.build_children/2`.
  # ---------------------------------------------------------------------------

  @doc false
  @spec try_compile(module(), String.t()) ::
          {:ok, binary()}
          | {:error, {:compile_error, String.t()}}
          | {:error, {:compile_ok_but_module_not_in_results, module(), [module()]}}
  def try_compile(mod, path) do
    # `Code.compile_file/1` returns a raw list `[{module, binary}, ...]`,
    # NOT `{:ok, list}`. Pluck the entry matching `mod` and return its
    # bytecode; everything else is for `purge_and_load_binary/3` to install.
    #
    # `ignore_module_conflict: true` suppresses the
    # "redefining module Foo" warning that would otherwise fire for every
    # module defined in `path`. A reload's whole point is to redefine; the
    # warning is informational noise — and the surrounding test gate
    # (`--warnings-as-errors`) would otherwise fail the run. Saved-and-
    # restored in a try/after so unrelated callers keep their default
    # compiler options.
    #
    # NOTE: Code.compiler_options/1 is VM-global mutable state. Concurrent
    # callers of try_compile/2 would step on each other's flag flip and
    # could swallow a legitimate "redefining module" warning from a
    # parallel compile. Reload is intentionally single-threaded today:
    # reload/1 runs in the caller process, FileWatcher's :flush is
    # synchronous, and operator iex sessions serialise naturally. If a
    # future async-reload path lands (e.g. Task per reload), gate this
    # save/restore with a per-VM lock (:global.set_lock/2) BEFORE
    # flipping the flag — see the moduledoc re-arm note.
    prior = Code.compiler_options()
    _ = Code.compiler_options(ignore_module_conflict: true)

    try do
      results = Code.compile_file(path)

      case Enum.find(results, fn {m, _bin} -> m == mod end) do
        {^mod, bytecode} ->
          {:ok, bytecode}

        nil ->
          {:error, {:compile_ok_but_module_not_in_results, mod, Enum.map(results, &elem(&1, 0))}}
      end
    rescue
      # `File.Error` covers the source-file-moved-between-original-compile-and-
      # reload case (e.g. a refactor renames `foo.ex` to `bar.ex` and the
      # FileWatcher fires for the old path before the path resolution updates).
      # Without `File.Error` here the exception propagates uncaught and crashes
      # the caller; with it the caller sees a clean tagged-tuple error.
      e in [
        CompileError,
        SyntaxError,
        TokenMissingError,
        MismatchedDelimiterError,
        File.Error
      ] ->
        {:error, {:compile_error, Exception.message(e)}}
    after
      _ = Code.compiler_options(prior)
    end
  end

  @doc false
  @spec purge_and_load_binary(module(), String.t(), binary()) ::
          :ok | {:error, {:load_failed, term()}}
  def purge_and_load_binary(mod, path, bytecode) do
    # `:code.purge/1` returns true/false depending on whether any process was
    # killed in the purge; the plugin GenServer is already stopped at this
    # point so the return is informational only.
    _ = :code.purge(mod)

    case :code.load_binary(mod, String.to_charlist(path), bytecode) do
      {:module, ^mod} -> :ok
      {:error, reason} -> {:error, {:load_failed, reason}}
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec locate_source(module()) :: {:ok, String.t()} | {:error, :source_path_unknown}
  defp locate_source(mod) do
    case mod.module_info(:compile)[:source] do
      nil -> {:error, :source_path_unknown}
      source_charlist -> {:ok, List.to_string(source_charlist)}
    end
  rescue
    # `module_info/1` raises `UndefinedFunctionError` if the module is not
    # loaded; surface that as the same logical error as a missing source.
    UndefinedFunctionError -> {:error, :source_path_unknown}
  end

  @spec module_vsn(module()) :: {:ok, term()}
  defp module_vsn(mod) do
    case mod.module_info(:attributes)[:vsn] do
      nil -> {:ok, nil}
      [single] -> {:ok, single}
      list when is_list(list) -> {:ok, list}
      other -> {:ok, other}
    end
  rescue
    UndefinedFunctionError -> {:ok, nil}
  end

  # `PluginManager.stop/1` returns `:ok | {:error, term}`; wrap it to keep the
  # `with` chain readable. A `:not_found` return is treated as success because
  # an already-stopped plugin is a valid pre-state for the load step.
  @spec stop_plugin(module()) :: :ok | {:error, {:stop_failed, term()}}
  defp stop_plugin(mod) do
    case Eclipse.PluginManager.stop(mod) do
      :ok -> :ok
      {:error, :not_found} -> :ok
      {:error, reason} -> {:error, {:stop_failed, reason}}
    end
  end

  # `PluginManager.start/1` returns `:ok | {:error, term}`; wrap the failure
  # form as `{:start_failed, _}` so callers can distinguish stop-side from
  # start-side faults.
  @spec start_plugin(module()) :: :ok | {:error, {:start_failed, term()}}
  defp start_plugin(mod) do
    case Eclipse.PluginManager.start(mod) do
      :ok -> :ok
      {:ok, _pid} -> :ok
      {:error, reason} -> {:error, {:start_failed, reason}}
    end
  end
end
