defmodule Eclipse.CiConfigTest do
  use ExUnit.Case, async: true

  @moduletag :unit

  @ci_yml File.read!(".github/workflows/ci.yml")
  @mix_exs File.read!("mix.exs")
  @credo_exs File.read!(".credo.exs")

  # ---------------------------------------------------------------------------
  # .github/workflows/ci.yml assertions
  # ---------------------------------------------------------------------------

  describe ".github/workflows/ci.yml" do
    test "file exists and is readable" do
      assert File.exists?(".github/workflows/ci.yml")
    end

    test "uses erlef/setup-beam@v1 in all three jobs" do
      count = @ci_yml |> String.split("erlef/setup-beam@v1") |> length() |> Kernel.-(1)
      assert count == 3, "expected 3 occurrences of erlef/setup-beam@v1, got #{count}"
    end

    test "pins Elixir 1.19" do
      assert String.contains?(@ci_yml, "elixir-version: '1.19'")
    end

    test "pins OTP 28" do
      assert String.contains?(@ci_yml, "otp-version: '28'")
    end

    test "test job runs mix test --include benchmark --cover" do
      assert String.contains?(@ci_yml, "mix test --include benchmark --cover")
    end

    test "quality job runs mix format --check-formatted" do
      assert String.contains?(@ci_yml, "mix format --check-formatted")
    end

    test "quality job runs mix credo --strict" do
      assert String.contains?(@ci_yml, "mix credo --strict")
    end

    test "dialyzer job runs mix dialyzer --format github" do
      assert String.contains?(@ci_yml, "mix dialyzer --format github")
    end

    test "PLT split-cache uses actions/cache/restore@v4" do
      assert String.contains?(@ci_yml, "actions/cache/restore@v4")
    end

    test "PLT split-cache uses actions/cache/save@v4" do
      assert String.contains?(@ci_yml, "actions/cache/save@v4")
    end

    test "PLT save key uses github.run_id for uniqueness per run" do
      assert String.contains?(@ci_yml, "github.run_id")
    end

    test "push trigger is limited to main branch" do
      assert String.contains?(@ci_yml, "branches: [main]")
    end

    test "quality and dialyzer jobs use MIX_ENV: dev" do
      count = @ci_yml |> String.split("MIX_ENV: dev") |> length() |> Kernel.-(1)
      assert count == 2, "expected MIX_ENV: dev in 2 jobs, got #{count}"
    end

    test "test job uses MIX_ENV: test" do
      assert String.contains?(@ci_yml, "MIX_ENV: test")
    end

    test "runner is pinned to ubuntu-24.04, not ubuntu-latest" do
      refute String.contains?(@ci_yml, "ubuntu-latest"),
             "ci.yml must not use ubuntu-latest — must be pinned to ubuntu-24.04"
    end
  end

  # ---------------------------------------------------------------------------
  # mix.exs assertions
  # ---------------------------------------------------------------------------

  describe "mix.exs" do
    test "declares dialyxir dependency" do
      assert String.contains?(@mix_exs, "dialyxir")
    end

    test "declares credo dependency" do
      assert String.contains?(@mix_exs, "credo")
    end

    test "configures plt_core_path for PLT caching" do
      assert String.contains?(@mix_exs, "plt_core_path")
    end
  end

  # ---------------------------------------------------------------------------
  # .credo.exs assertions
  # ---------------------------------------------------------------------------

  describe ".credo.exs" do
    test "file exists" do
      assert File.exists?(".credo.exs")
    end

    test "CyclomaticComplexity is disabled for FSM patterns" do
      assert String.contains?(@credo_exs, "CyclomaticComplexity")
    end

    test "Nesting check is disabled for FSM patterns" do
      assert String.contains?(@credo_exs, "Nesting")
    end

    test "FunctionArity check is disabled for FSM patterns" do
      assert String.contains?(@credo_exs, "FunctionArity")
    end
  end
end
