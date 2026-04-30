defmodule Eclipse.TeardownGrepTest do
  @moduledoc """
  Phase 05.2 acceptance grep tests for **Req. 1** and **Req. 2**.

  - Req. 1: tear down the Phase 5/5.1 pipeline-era surface (the runner module,
    the supervisor, the Plugin macro attributes, the per-direction GenServer
    bridge atoms, the dispatch helpers).
  - Req. 2: remove the historical text-prefix proxy command path (SEED-001).

  Req. 3 (DataUnit absence) was previously a third gate here; dropped per
  SEED-002 — the deleted Phase 5/5.1 carrier struct's identifiers compile-fail
  on any reference, so the compiler is the gate and the grep added no value.

  Each test runs `git grep -lE <pattern> -- lib/ test/` and filters this file's
  own path out of the results — the patterns themselves contain the forbidden
  identifier strings, so a naive grep would self-match. Filtering self is the
  documented Plan 07 trick (see plan_07 PLAN.md §Task 1 step 6) and lets the
  patterns stay readable as constants.

  When this test fails, the failure message names the offending file(s) — open
  them and either rewrite the offending code path or, if the reference is
  intentional and adds documentation value, route the identifier through
  `String.to_atom/1` (or similar runtime construction) so the literal text
  does not appear as source.
  """
  use ExUnit.Case, async: true
  @moduletag :teardown_grep

  @req1_pattern "Eclipse\\.Pipeline|PipelineSupervisor|@eclipse_pipelines|@eclipse_priority|__eclipse_pipelines__|__eclipse_priority__|handle_server_line|handle_client_command|:pipeline_server_line|:pipeline_client_command|pipeline_plugins|rebuild_pipeline_lists"
  @req2_pattern "proxy_command|dispatch_command|__eclipse_client_command__|#eclipse "

  @self_path "test/eclipse/teardown_grep_test.exs"

  test "Req. 1 — no pipeline-era surface in lib/ and test/" do
    assert offending_paths(@req1_pattern) == [],
           "Req. 1 grep matched in #{inspect(offending_paths(@req1_pattern))}"
  end

  test "Req. 2 — no proxy_command / text-prefix surface in lib/ and test/" do
    assert offending_paths(@req2_pattern) == [],
           "Req. 2 grep matched in #{inspect(offending_paths(@req2_pattern))}"
  end

  # ----------------------------------------------------------------------------
  # Helpers
  # ----------------------------------------------------------------------------

  # Returns the list of files matching `pattern` under lib/ and test/, with this
  # test file filtered out (it contains the pattern strings themselves).
  defp offending_paths(pattern) do
    {paths_str, _exit} = System.cmd("git", ["grep", "-lE", pattern, "--", "lib/", "test/"])

    paths_str
    |> String.split("\n", trim: true)
    |> Enum.reject(&(&1 == @self_path))
  end
end
