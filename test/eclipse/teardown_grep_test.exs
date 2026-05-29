defmodule Eclipse.TeardownGrepTest do
  @moduledoc """
  Grep-based regression gates over `lib/` and `test/`. Each test runs
  `git grep -lE <pattern>` and fails if a forbidden pattern reappears anywhere
  in the source. This file filters its own path out of the results, since the
  pattern constants themselves contain the forbidden strings.

  Gates:

  - **Req. 1** — no pipeline-era surface: the old runner module, the
    supervisor, the Plugin macro attributes, the per-direction GenServer bridge
    atoms, and the dispatch helpers.
  - **Req. 2** — no text-prefix proxy-command path (client → proxy is
    GMCP-only).
  - **Req. 3** — no back-compat residuals: stale-prose phrases
    (`legacy 5.2 callers`, `backward(s) compat…`, `back-compat`/`back compat` —
    the `backwards? compat` / `back[- ]compat` alternatives catch the hyphen,
    space, and trailing-`s` variants), `# Phase N.M` framing, and retired
    attribute references (`@trigger`, `@eclipse_alias`, `@eclipse_pipelines`,
    `@eclipse_priority` — `@trigger_tables` is excluded via the terminator
    class `($|[^_a-zA-Z0-9])`).
  - **Doc-clarity** — no GSD planning-process labels in shipped comments/docs:
    `Plan NN`, `Phase N`, `D-NN`, `T-NN-NN`, `UAT-N`, `SEED-N`, `Pitfall N`,
    `REVIEW REVISION`, and the garbled `(timer fields)` / `(reactive)` sweep
    artifacts. Comments must describe what the code does in present tense;
    durable requirement IDs (`Req`, `STR-NN`, `NET-NN`, `PLG-NN`, `SPEC`) are
    kept and deliberately NOT matched here.

  POSIX ERE has no `\\b` word-boundary anchor; patterns that need one use an
  explicit terminator class `($|[^_a-zA-Z0-9])` instead, which distinguishes
  `@trigger` (followed by space/period/end-of-line) from `@trigger_tables`
  (followed by `_`, an identifier character).

  When a test fails, the message names the offending file(s) — rewrite the
  comment present-tense (drop the label), or, if a literal identifier is
  genuinely needed, construct it at runtime (e.g. `String.to_atom/1`) so the
  text does not appear as source.
  """
  use ExUnit.Case, async: true
  @moduletag :teardown_grep

  @req1_pattern "Eclipse\\.Pipeline|PipelineSupervisor|@eclipse_pipelines|@eclipse_priority|__eclipse_pipelines__|__eclipse_priority__|handle_server_line|handle_client_command|:pipeline_server_line|:pipeline_client_command|pipeline_plugins|rebuild_pipeline_lists"
  @req2_pattern "proxy_command|dispatch_command|__eclipse_client_command__|#eclipse "
  @req3_pattern "legacy [0-9]+\\.[0-9]+|backwards? compat|back[- ]compat|Phase [0-9]+\\.[0-9]+ will|# Phase [0-9]|@trigger($|[^_a-zA-Z0-9])|@eclipse_alias($|[^_a-zA-Z0-9])|@eclipse_pipelines($|[^_a-zA-Z0-9])|@eclipse_priority($|[^_a-zA-Z0-9])"

  # GSD planning-process labels — forbidden in shipped comments/docs. Durable
  # requirement IDs (Req, STR-NN, NET-NN, PLG-NN, SPEC) are intentionally absent.
  @planning_label_pattern "Plan [0-9]|Phase [0-9]|D-[0-9]|T-[0-9]+-[0-9]|UAT-[0-9]|SEED-[0-9]|Pitfall [0-9]|REVIEW REVISION|\\(timer fields\\)|\\(reactive\\)"

  @self_path "test/eclipse/teardown_grep_test.exs"

  test "Req. 1 — no pipeline-era surface in lib/ and test/" do
    assert offending_paths(@req1_pattern) == [],
           "Req. 1 grep matched in #{inspect(offending_paths(@req1_pattern))}"
  end

  test "Req. 2 — no proxy_command / text-prefix surface in lib/ and test/" do
    assert offending_paths(@req2_pattern) == [],
           "Req. 2 grep matched in #{inspect(offending_paths(@req2_pattern))}"
  end

  test "Req. 3 — no residual back-compat surface in lib/ and test/" do
    assert offending_paths(@req3_pattern) == [],
           "Req. 3 grep matched in #{inspect(offending_paths(@req3_pattern))}"
  end

  test "doc-clarity — no GSD planning-process labels in lib/ and test/" do
    assert offending_paths(@planning_label_pattern) == [],
           "planning-label grep matched in #{inspect(offending_paths(@planning_label_pattern))}"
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
