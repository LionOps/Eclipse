defmodule Eclipse.FileWatcher do
  @moduledoc """
  Dev-mode filesystem watcher that triggers `Eclipse.Reload.reload/1` for
  plugin source files on save. Backed by the `:file_system` library
  (inotify on Linux, FSEvents on macOS, ReadDirectoryChangesW on Windows).

  ## Dev-only

  The watcher is conditionally added to the supervision tree only when
  `Mix.env() == :dev`. Production proxies never carry it; the
  `Eclipse.Application.build_children/2` helper enumerates the children
  list per env so the gate is a single explicit branch and the test suite
  can exercise both env paths without spinning up a real supervisor.

  ## 200ms debounce

  Editor saves frequently fire multiple `:file_event` messages within a
  few milliseconds (write → rename → close). A single 200ms debounce
  window coalesces them: the first event after an idle period schedules a
  `:flush`; subsequent events inside the window cancel-and-reschedule the
  timer so the reload runs once after the burst settles.

  ## `.ex` filter + allowlist

  Two gates on each incoming `:file_event`:

    1. The path must end in `.ex` — `.exs` files are deliberately ignored
       to avoid test-suite collisions in dev.
    2. The path must resolve under one of `state.allowed_dirs` (default
       `["lib/eclipse/plugins"]`). Path-traversal attempts (`..`-bearing
       paths) are rejected by `Path.expand/1` + `String.starts_with?/2`
       containment check.

  Core modules outside `lib/eclipse/plugins/` (e.g. ConnectionHandler,
  PluginManager) require an explicit proxy restart; hot-reloading core
  modules from a watcher mid-traffic is too risky and is out of scope.

  ## `in_flight` guard

  A boolean `state.in_flight` flag prevents reentrant reloads while one is
  running. Events that arrive during an in-flight reload accumulate into
  `state.pending` but do NOT restart the debounce timer. After the
  current reload completes the flag clears.

  ## Pending-drain re-arm at end of `:flush`

  After processing a flush batch, if `state.pending` is still non-empty
  (because events accumulated during the synchronous reload loop), the
  handler arms a fresh debounce timer so those events get reloaded too.

  Under the v1 synchronous `:flush` handler design this re-arm is
  structurally unreachable from natural message flow: the GenServer
  callback serializes, so any `{:file_event, ...}` messages that arrive
  during the reload loop sit in the mailbox until this callback returns.
  By the time the re-arm check runs, no in-flight branch has fired and
  `state.pending` is empty. The re-arm code remains as defense-in-depth
  for a future async-reload implementation (e.g. spawning a Task per
  reload). The companion test exercises the path by injecting
  `pending` entries plus `in_flight: true` directly via
  `:sys.replace_state/3` before sending `:flush`; a manual-`send/2`-based
  test would not reach the guard because of the mailbox serialization
  described above.

  ## Path-to-module reverse lookup

  When a file event fires, the watcher needs to know which module that
  source belongs to. `:code.all_loaded/0` returns `[{mod, source_charlist}
  | ...]`; scanning the list for an entry whose source matches the
  incoming path gives the module. New files not yet loaded into the VM
  return `nil` — there's nothing to reload yet (the operator must
  manually compile and load the new module first).
  """

  use GenServer
  require Logger

  @debounce_ms 200
  @default_dirs ["lib/eclipse/plugins"]

  @doc """
  Start the watcher under the supervision tree.

  Accepts an optional `:dirs` keyword (list of dir strings to watch). The
  default `["lib/eclipse/plugins"]` matches Eclipse's plugin layout —
  callers should not override unless they are restructuring the plugin
  source tree.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    dirs = Keyword.get(opts, :dirs, @default_dirs)

    # Best-effort start: in CI / sandboxed envs the OS file-event backend
    # (inotify on Linux, FSEvents on macOS) may be unavailable. FileSystem
    # returns `:ignore` in that case and `:error` for unexpected failures.
    # The watcher process can still receive synthetic `{:file_event, ...}`
    # messages from tests, and the dev workflow surfaces the missing
    # backend via a Logger.warning instead of crashing the whole proxy.
    watcher_pid =
      case FileSystem.start_link(dirs: dirs) do
        {:ok, pid} ->
          FileSystem.subscribe(pid)
          pid

        :ignore ->
          Logger.warning(
            "Eclipse.FileWatcher: OS file-event backend unavailable; running with no-op watcher " <>
              "(synthetic file_event messages still processed)"
          )

          nil

        {:error, reason} ->
          Logger.warning(
            "Eclipse.FileWatcher: failed to start file_system backend — #{inspect(reason)}; " <>
              "running with no-op watcher"
          )

          nil
      end

    # Two test-only injection points:
    #   * `:reload_fun` — replaces the real `Eclipse.Reload.reload/1` call so
    #     the test can count invocations or simulate failure without
    #     touching live bytecode.
    #   * `:path_to_module_fun` — replaces the `:code.all_loaded/0` walk so
    #     the test can map an arbitrary temp path to any module name without
    #     having to actually load that module from the temp path.
    #
    # Production callers omit both keys and the defaults are used.
    reload_fun = Keyword.get(opts, :reload_fun, &Eclipse.Reload.reload/1)
    path_to_module_fun = Keyword.get(opts, :path_to_module_fun, &default_path_to_module/1)

    state = %{
      watcher: watcher_pid,
      allowed_dirs: Enum.map(dirs, &Path.expand/1),
      pending: MapSet.new(),
      timer: nil,
      in_flight: false,
      reload_fun: reload_fun,
      path_to_module_fun: path_to_module_fun
    }

    {:ok, state}
  end

  @impl GenServer
  def handle_info({:file_event, _watcher_pid, {path, _events}}, state) do
    cond do
      not plugin_source?(path, state.allowed_dirs) ->
        {:noreply, state}

      state.in_flight ->
        # A reload is currently running. Accumulate the path into pending
        # but do NOT reset the debounce timer — the post-flush re-arm
        # guard will pick this up.
        {:noreply, %{state | pending: MapSet.put(state.pending, path)}}

      true ->
        new_pending = MapSet.put(state.pending, path)
        new_timer = reset_timer(state.timer, @debounce_ms)
        {:noreply, %{state | pending: new_pending, timer: new_timer}}
    end
  end

  def handle_info({:file_event, _watcher_pid, :stop}, state) do
    Logger.info("Eclipse.FileWatcher: watcher stopped — no further events will be processed")
    {:noreply, state}
  end

  def handle_info(:flush, state) do
    # Snapshot the pending paths and mark in_flight BEFORE running any
    # reloads. The in_flight flag gates the {:file_event, ...} branch from
    # restarting the debounce timer mid-reload.
    paths = state.pending
    state = %{state | pending: MapSet.new(), timer: nil, in_flight: true}

    Enum.each(paths, fn path ->
      case state.path_to_module_fun.(path) do
        nil ->
          # New or stray source — nothing loaded yet matches this path.
          # Skip silently; operator must `iex> Code.compile_file/1` it.
          :ok

        mod ->
          case state.reload_fun.(mod) do
            :ok ->
              :ok

            {:error, reason} ->
              Logger.warning(
                "Eclipse.FileWatcher: reload of #{inspect(mod)} failed — #{inspect(reason)}"
              )
          end
      end
    end)

    # Re-arm guard — defense-in-depth for a future async-reload
    # implementation. Under the v1 synchronous handler design, state.pending
    # is always empty here because the GenServer callback serialised every
    # file_event that arrived during the reload loop above; those events
    # sit in the mailbox until this callback returns. The companion test
    # exercises this branch by injecting pending + in_flight: true via
    # :sys.replace_state/3 before sending :flush.
    state = %{state | in_flight: false}

    next_timer =
      if MapSet.size(state.pending) > 0 do
        Process.send_after(self(), :flush, @debounce_ms)
      else
        nil
      end

    {:noreply, %{state | timer: next_timer}}
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # Two gates:
  #   1. Path ends in `.ex` — `.exs` are deliberately excluded.
  #   2. Path resolves under one of allowed_dirs after Path.expand, which
  #      eliminates ../ traversal attempts.
  defp plugin_source?(path, allowed_dirs) do
    String.ends_with?(path, ".ex") and under_allowed_dir?(path, allowed_dirs)
  end

  defp under_allowed_dir?(path, allowed_dirs) do
    expanded = Path.expand(path)

    Enum.any?(allowed_dirs, fn dir ->
      expanded == dir or String.starts_with?(expanded, dir <> "/")
    end)
  end

  # Reverse-lookup: scan loaded modules for one whose original source path
  # matches the incoming file event path. Returns nil if none — the watcher
  # treats that as "nothing to reload" rather than an error.
  #
  # Performance trade-off: O(loaded_modules) with a Path.expand syscall per
  # candidate. On a typical Elixir app :code.all_loaded/0 returns
  # 1-3k entries, and a debounced editor save fires 3-5 events — so a single
  # save can do 10k-25k Path.expand calls. This is dev-only (gated by
  # Mix.env() == :dev) and is acceptable under the v1 single-threaded
  # synchronous flush model where event bursts coalesce inside the 200ms
  # debounce window. If a future async-reload path lands (Task per reload)
  # or the loaded-module count grows substantially, build a reverse
  # %{expanded_path => module} map at watcher init and refresh it
  # incrementally on :code.load_binary/3.
  defp default_path_to_module(path) do
    expanded = Path.expand(path)

    Enum.find_value(:code.all_loaded(), fn {mod, src} ->
      case src do
        src when is_list(src) ->
          if Path.expand(List.to_string(src)) == expanded, do: mod, else: nil

        _ ->
          nil
      end
    end)
  end

  defp reset_timer(nil, ms), do: Process.send_after(self(), :flush, ms)

  defp reset_timer(ref, ms) do
    _ = Process.cancel_timer(ref)
    Process.send_after(self(), :flush, ms)
  end
end
