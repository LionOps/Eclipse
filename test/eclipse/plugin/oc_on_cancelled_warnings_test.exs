defmodule Eclipse.Plugin.OnCancelledWarningsTest do
  @moduledoc """
  Phase 6.3 HUMAN-UAT Test 1 / REVIEW WR-02 verification — proves the
  macro-generated `handle_info` clause does NOT warn
  `variable "reason" is unused` under `mix compile --warnings-as-errors --force`
  when the user's body does not reference the bound variable.

  Complements the existing `Code.eval_string`-based tests in
  `oc_on_cancelled_test.exs` (which cannot catch this warning because
  `Code.eval_string` does not propagate `--warnings-as-errors` to in-test
  eval'd modules).

  Each test:
  1. Synthesizes a minimal mix project in a unique `System.tmp_dir!()`
     subdirectory that depends on the parent Eclipse project via `path:`.
  2. Writes a `lib/fixture.ex` containing a plugin module that exercises
     the macro shape under test.
  3. Shells out to `mix compile --warnings-as-errors --force` (the ONLY
     reliable way to assert no warnings; `Code.eval_string` does not
     propagate the flag).
  4. Asserts exit code 0 and no `variable "reason" is unused` substring
     in the captured output.

  Cleanup is registered per-test via `on_exit` so failed tests still
  release their temp dirs.
  """
  use ExUnit.Case, async: false

  @moduletag :warnings_check

  # WR-02 / 06.3-HUMAN-UAT Test 1: bound-variable wildcard, body does NOT
  # reference the bound variable. Before the macro fix, this emitted
  # `warning: variable "reason" is unused` from the synthesized
  # `handle_info({:chain_cancelled, _, reason}, state)` clause and failed
  # under `--warnings-as-errors`. After the fix, the macro wraps the body
  # with `_ = reason; <body>` so the warning is suppressed while the
  # binding name remains `reason` in the head pattern (D-08 preserved).
  @tag :wr_02
  test "per-def oc_on_cancelled with bound-variable wildcard compiles cleanly under --warnings-as-errors when body does not reference the bound variable" do
    fixture = ~S"""
    defmodule EclipseWarnTest.Fixture1 do
      use Eclipse.Plugin, name: :ew_fixture_1, deps: []

      oc_on_cancelled do
        reason -> state
      end

      oc_match {:line, ~r/^start$/, reset_on_prompt: false, idle_timeout: 60_000}
      oc_then {:line, ~r/^stop$/}
      def on_startstop(_, _, _, state), do: {:ok, state}
    end
    """

    temp_dir = build_temp_project(fixture)
    on_exit(fn -> File.rm_rf!(temp_dir) end)

    {output, exit_code} = compile_with_warnings_as_errors(temp_dir)

    assert exit_code == 0,
           "Expected clean compile under --warnings-as-errors but got exit code #{exit_code}.\nOutput:\n#{output}"

    refute output =~ ~s|variable "reason" is unused|,
           "Expected no 'variable \"reason\" is unused' warning but got:\n#{output}"

    refute output =~ "warnings were treated as errors",
           "Expected no warnings-treated-as-errors line but got:\n#{output}"
  end

  # D-08 preservation: when the body DOES reference the bound `reason`
  # variable by name, the wrap (`_ = reason; <body>`) must NOT shadow the
  # binding — `reason` remains in scope inside the body and resolves to the
  # value bound in the def head pattern. Asserts the binding name is not
  # mangled to `_reason` or otherwise.
  @tag :wr_02
  test "D-08 var-name preservation — body that references the bound reason variable still compiles cleanly" do
    fixture = ~S"""
    defmodule EclipseWarnTest.Fixture2 do
      use Eclipse.Plugin, name: :ew_fixture_2, deps: []

      oc_on_cancelled do
        reason ->
          send(self(), {:cancelled_for, reason})
          state
      end

      oc_match {:line, ~r/^a$/, reset_on_prompt: false, idle_timeout: 60_000}
      oc_then {:line, ~r/^b$/}
      def on_ab(_, _, _, state), do: {:ok, state}
    end
    """

    temp_dir = build_temp_project(fixture)
    on_exit(fn -> File.rm_rf!(temp_dir) end)

    {output, exit_code} = compile_with_warnings_as_errors(temp_dir)

    assert exit_code == 0,
           "Expected clean compile under --warnings-as-errors (D-08 preservation) but got exit code #{exit_code}.\nOutput:\n#{output}"

    refute output =~ "undefined function reason",
           "Expected no 'undefined function reason' error (binding should remain in scope inside body) but got:\n#{output}"

    refute output =~ "undefined variable reason",
           "Expected no 'undefined variable reason' error (binding should remain in scope inside body) but got:\n#{output}"
  end

  # Module-default emitter coverage: `oc_on_cancelled_default` shares the
  # same shape via `build_module_default_on_cancelled_clauses/3`. The fix
  # wires the same `wrap_unused_reason_ast/2` helper into both emitters so
  # they cannot drift; this test exercises the second emitter site.
  @tag :wr_02
  test "module-default oc_on_cancelled_default with bound-variable wildcard compiles cleanly under --warnings-as-errors when body does not reference the bound variable" do
    fixture = ~S"""
    defmodule EclipseWarnTest.Fixture3 do
      use Eclipse.Plugin, name: :ew_fixture_3, deps: []

      oc_on_cancelled_default do
        reason -> state
      end

      oc_match {:line, ~r/^a$/, reset_on_prompt: false, idle_timeout: 60_000}
      oc_then {:line, ~r/^b$/}
      def on_ab(_, _, _, state), do: {:ok, state}
    end
    """

    temp_dir = build_temp_project(fixture)
    on_exit(fn -> File.rm_rf!(temp_dir) end)

    {output, exit_code} = compile_with_warnings_as_errors(temp_dir)

    assert exit_code == 0,
           "Expected clean compile under --warnings-as-errors (module-default emitter) but got exit code #{exit_code}.\nOutput:\n#{output}"

    refute output =~ ~s|variable "reason" is unused|,
           "Expected no 'variable \"reason\" is unused' warning from module-default emitter but got:\n#{output}"

    refute output =~ "warnings were treated as errors",
           "Expected no warnings-treated-as-errors line but got:\n#{output}"
  end

  # WR-01: a body that references NEITHER `reason` NOR `state` must also
  # compile cleanly under `--warnings-as-errors`. The def head unhygienically
  # binds BOTH `reason` (when written as a bare var) AND `state` via
  # `var!(state)`. The prior WR-02 fix only suppressed the `reason` unused
  # warning; an author writing `:cancel_on -> :ok` (literal-atom reason with
  # a state-free body) hit the same compile failure for `state` unused.
  # The follow-up extends `wrap_unused_reason_ast/2` to ALWAYS prepend
  # `_ = var!(state)`, suppressing the state-side warning regardless of
  # reason shape. This fixture uses a literal-atom reason so neither variable
  # is referenced by the body — exercising the state-side wrap in isolation.
  @tag :wr_01
  test "literal-atom reason with body that references neither reason nor state compiles cleanly under --warnings-as-errors (WR-01)" do
    fixture = ~S"""
    defmodule EclipseWarnTest.Fixture4 do
      use Eclipse.Plugin, name: :ew_fixture_4, deps: []

      oc_on_cancelled do
        :cancel_on -> :ok
      end

      oc_match {:line, ~r/^a$/, reset_on_prompt: false, idle_timeout: 60_000}
      oc_then {:line, ~r/^b$/}
      def on_ab(_, _, _, state), do: {:ok, state}
    end
    """

    temp_dir = build_temp_project(fixture)
    on_exit(fn -> File.rm_rf!(temp_dir) end)

    {output, exit_code} = compile_with_warnings_as_errors(temp_dir)

    assert exit_code == 0,
           "Expected clean compile under --warnings-as-errors (WR-01: body uses neither reason nor state) but got exit code #{exit_code}.\nOutput:\n#{output}"

    refute output =~ ~s|variable "state" is unused|,
           "Expected no 'variable \"state\" is unused' warning but got:\n#{output}"

    refute output =~ ~s|variable "reason" is unused|,
           "Expected no 'variable \"reason\" is unused' warning but got:\n#{output}"

    refute output =~ "warnings were treated as errors",
           "Expected no warnings-treated-as-errors line but got:\n#{output}"
  end

  # ---------------------------------------------------------------------------
  # Test helpers
  # ---------------------------------------------------------------------------

  # Synthesize a minimal mix project in System.tmp_dir!() that depends on
  # the parent Eclipse project via `path:`, write the fixture source under
  # `lib/fixture.ex`, and return the temp dir path. The caller is
  # responsible for `on_exit(fn -> File.rm_rf!(temp_dir) end)`.
  defp build_temp_project(fixture_source) do
    unique = :erlang.unique_integer([:positive])
    temp_dir = Path.join(System.tmp_dir!(), "eclipse_warn_test_#{unique}")
    File.mkdir_p!(Path.join(temp_dir, "lib"))

    eclipse_root = Path.expand("../../..", __DIR__)

    mix_exs = """
    defmodule EclipseWarnTest.MixProject do
      use Mix.Project

      def project do
        [
          app: :eclipse_warn_test_#{unique},
          version: "0.0.1",
          elixir: "~> 1.17",
          deps: deps()
        ]
      end

      def application, do: [extra_applications: [:logger]]

      defp deps do
        [{:eclipse, path: #{inspect(eclipse_root)}}]
      end
    end
    """

    File.write!(Path.join(temp_dir, "mix.exs"), mix_exs)
    File.write!(Path.join([temp_dir, "lib", "fixture.ex"]), fixture_source)

    temp_dir
  end

  # Run `mix deps.get` then `mix compile --warnings-as-errors --force` in
  # the temp project and return `{output, exit_code}`. Output is combined
  # stdout/stderr. Uses `MIX_ENV=dev` (the default) because the temp project
  # has no test-only deps to resolve — compiling under `MIX_ENV=test` would
  # force the parent Eclipse project to also compile its `test/support/*.ex`
  # fixtures as a transitive cost, adding multi-second compile time per
  # test and risking warnings from test-support code surfacing as if they
  # came from the fixture. This is a pure compile-warning check, so `dev`
  # is the correct env (IN-01 fix).
  defp compile_with_warnings_as_errors(temp_dir) do
    # IN-08 fix: capture deps.get exit code and raise with a helpful message
    # on failure. Previously the exit code was discarded (`_ = System.cmd(...)`);
    # if `deps.get` failed (no network, missing ~/.hex/, corporate proxy), the
    # subsequent `mix compile` failed with "module Eclipse not available" and
    # the test author debugged the wrong layer. Surface the real root cause
    # by asserting on the deps.get exit code with the captured output, so a
    # network/cache failure produces an explicit diagnostic pointing at the
    # right layer instead of a misleading "module Eclipse not available".
    {deps_output, deps_exit_code} =
      System.cmd("mix", ["deps.get"],
        cd: temp_dir,
        stderr_to_stdout: true,
        env: [{"MIX_ENV", "dev"}]
      )

    if deps_exit_code != 0 do
      raise """
      mix deps.get failed (exit #{deps_exit_code}) for warnings-as-errors test fixture.
      This test requires network access OR a populated ~/.hex/ cache for the parent
      Eclipse project's transitive deps (the fixture mix.exs depends on Eclipse via
      path:, which transitively pulls Eclipse's own deps).

      Output:
      #{deps_output}
      """
    end

    System.cmd("mix", ["compile", "--warnings-as-errors", "--force"],
      cd: temp_dir,
      stderr_to_stdout: true,
      env: [{"MIX_ENV", "dev"}]
    )
  end
end
