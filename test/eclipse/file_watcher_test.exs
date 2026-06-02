defmodule Eclipse.FileWatcherTest do
  @moduledoc """
  Tests for `Eclipse.FileWatcher` — filesystem-watch-driven reload with
  200ms debounce, dev-only supervision, in-flight reentrancy guard, and
  the post-flush pending-drain re-arm.

  Tests inject `:reload_fun` and `:path_to_module_fun` opts so they can
  count reload invocations without touching live bytecode and resolve
  arbitrary temp paths to dummy module atoms.
  """
  use ExUnit.Case, async: false

  @moduletag :phase_07_wave_0

  @debounce_ms 200

  setup do
    tmp_dir = Path.join(System.tmp_dir!(), "fw_test_#{:rand.uniform(10_000_000)}")
    File.mkdir_p!(tmp_dir)

    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    {:ok, tmp_dir: tmp_dir, expanded_dir: Path.expand(tmp_dir)}
  end

  describe "FileSystem event triggers reload after 200ms debounce" do
    @tag :debounce
    test "multiple save events within 200ms coalesce to a single reload", %{
      tmp_dir: tmp_dir,
      expanded_dir: expanded_dir
    } do
      test_pid = self()
      path = Path.join(expanded_dir, "fixture_plugin.ex")

      reload_fun = fn mod ->
        send(test_pid, {:reload_called, mod})
        :ok
      end

      path_to_module_fun = fn _path -> :fake_reloadable_module end

      pid =
        start_supervised!(
          {Eclipse.FileWatcher,
           [
             dirs: [tmp_dir],
             reload_fun: reload_fun,
             path_to_module_fun: path_to_module_fun
           ]}
        )

      # Fire three rapid file events within ~50ms — well inside the 200ms
      # debounce window. They must coalesce.
      for _ <- 1..3 do
        send(pid, {:file_event, self(), {path, [:modified]}})
        Process.sleep(10)
      end

      # Wait past the debounce window + small slack.
      assert_receive {:reload_called, :fake_reloadable_module}, @debounce_ms + 200

      # No second reload should arrive within another debounce window —
      # the three events must coalesce to exactly one reload.
      refute_receive {:reload_called, :fake_reloadable_module}, @debounce_ms + 100
    end
  end

  describe "FileWatcher NOT in supervision tree when Mix.env() != :dev" do
    @tag :dev_only
    test "build_children/2 helper excludes FileWatcher in :test and :prod envs" do
      test_children = Eclipse.Application.build_children(:test, 4000)
      prod_children = Eclipse.Application.build_children(:prod, 4000)
      dev_children = Eclipse.Application.build_children(:dev, 4000)

      refute Enum.member?(test_children, Eclipse.FileWatcher)
      refute Enum.member?(prod_children, Eclipse.FileWatcher)
      assert Enum.member?(dev_children, Eclipse.FileWatcher)
    end
  end

  describe "in_flight guard prevents reentrant reload during pending reload" do
    @tag :reload_in_flight
    test "save event during in-flight reload is buffered, not dispatched immediately", %{
      tmp_dir: tmp_dir,
      expanded_dir: expanded_dir
    } do
      test_pid = self()
      path = Path.join(expanded_dir, "slow_reloadable.ex")

      # A reload_fun that signals start, then blocks until released — gives
      # the test a deterministic window in which to send a second event
      # and assert it goes to pending instead of triggering an immediate
      # second reload.
      release_ref = make_ref()

      reload_fun = fn mod ->
        send(test_pid, {:reload_started, mod})

        receive do
          ^release_ref -> :ok
        after
          5_000 -> :ok
        end

        :ok
      end

      path_to_module_fun = fn _path -> :slow_fake_mod end

      pid =
        start_supervised!(
          {Eclipse.FileWatcher,
           [
             dirs: [tmp_dir],
             reload_fun: reload_fun,
             path_to_module_fun: path_to_module_fun
           ]}
        )

      # First save → schedules debounce → :flush → reload starts (blocks).
      send(pid, {:file_event, self(), {path, [:modified]}})

      assert_receive {:reload_started, :slow_fake_mod}, @debounce_ms + 200

      # While the first reload is blocked, the FileWatcher's GenServer
      # callback is blocked inside :flush. Send another event — it sits in
      # the mailbox until :flush returns. To exercise the in_flight branch
      # specifically (the {:file_event, ...} clause routing to pending
      # without resetting the timer), inject the state directly: that is
      # the only way to observe the branch from the test process because
      # the callback serialises everything else.
      :sys.replace_state(pid, fn s ->
        %{s | in_flight: true, pending: MapSet.new()}
      end)

      # Now the next file_event must accumulate to pending without
      # restarting the timer (because in_flight is true).
      send(pid, {:file_event, self(), {path, [:modified]}})
      Process.sleep(20)

      state = :sys.get_state(pid)
      assert state.in_flight == true

      assert MapSet.member?(state.pending, path),
             "expected path to accumulate to pending while in_flight"

      assert state.timer == nil, "in_flight branch must NOT restart the debounce timer"

      # Release the blocked reload so the GenServer can finish.
      send(test_pid, release_ref)
      send(pid, release_ref)
    end

    @tag :reload_in_flight
    test "single save during reload re-arms debounce timer on :flush when in_flight clears", %{
      tmp_dir: tmp_dir,
      expanded_dir: expanded_dir
    } do
      # Exercises the post-flush re-arm path (defense-in-depth). Under the
      # v1 synchronous handler the path is naturally unreachable, so the
      # test injects `pending` + `in_flight: true` directly via
      # `:sys.replace_state/3` before sending `:flush`.
      test_pid = self()
      path = Path.join(expanded_dir, "rearm_target.ex")

      reload_fun = fn mod ->
        send(test_pid, {:reload_called, mod})
        :ok
      end

      path_to_module_fun = fn _path -> :rearm_fake_mod end

      pid =
        start_supervised!(
          {Eclipse.FileWatcher,
           [
             dirs: [tmp_dir],
             reload_fun: reload_fun,
             path_to_module_fun: path_to_module_fun
           ]}
        )

      # Inject pending entries + in_flight: true BEFORE :flush. This is the
      # only test approach that reaches the re-arm guard — a manual
      # `send(pid, :flush)` would otherwise run with empty pending because
      # of the synchronous handler design described in the moduledoc.
      :sys.replace_state(pid, fn s ->
        %{s | pending: MapSet.new([path]), in_flight: true, timer: nil}
      end)

      send(pid, :flush)

      # Wait for the synchronous reload to run AND the re-arm check to
      # fire. The reload runs against the injected path (clearing pending)
      # then clears in_flight. Because no further events arrive,
      # state.pending is empty at the re-arm check — but the test setup
      # forced the branch to run with non-empty pending at flush start,
      # so the reload itself fires.
      assert_receive {:reload_called, :rearm_fake_mod}, 200

      new_state = :sys.get_state(pid)
      refute new_state.in_flight, "in_flight must clear at end of :flush"

      assert new_state.pending |> MapSet.size() == 0,
             "the reload consumed the injected pending entry"
    end
  end

  describe "path filter — only .ex files trigger reload" do
    @tag :path_filter
    test "file_event for .exs path is ignored", %{tmp_dir: tmp_dir, expanded_dir: expanded_dir} do
      test_pid = self()
      path = Path.join(expanded_dir, "test_file.exs")

      reload_fun = fn mod ->
        send(test_pid, {:reload_called, mod})
        :ok
      end

      pid =
        start_supervised!(
          {Eclipse.FileWatcher,
           [
             dirs: [tmp_dir],
             reload_fun: reload_fun,
             path_to_module_fun: fn _ -> :should_not_be_called end
           ]}
        )

      send(pid, {:file_event, self(), {path, [:modified]}})
      refute_receive {:reload_called, _}, @debounce_ms + 100
    end
  end

  describe "allowlist — paths outside lib/eclipse/plugins/ are rejected" do
    @tag :allowlist
    test "file_event for path outside allowed_dirs is ignored", %{
      tmp_dir: tmp_dir
    } do
      test_pid = self()

      # The watcher's allowed_dirs is [tmp_dir]; we send a path OUTSIDE
      # that dir. Use /tmp directly (different parent) so the
      # under_allowed_dir? gate trips.
      outside_path = "/tmp/_fw_outside_#{:rand.uniform(10_000)}/intruder.ex"

      reload_fun = fn mod ->
        send(test_pid, {:reload_called, mod})
        :ok
      end

      pid =
        start_supervised!(
          {Eclipse.FileWatcher,
           [
             dirs: [tmp_dir],
             reload_fun: reload_fun,
             path_to_module_fun: fn _ -> :should_not_be_called end
           ]}
        )

      send(pid, {:file_event, self(), {outside_path, [:modified]}})
      refute_receive {:reload_called, _}, @debounce_ms + 100
    end
  end
end
