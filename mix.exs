defmodule Eclipse.MixProject do
  use Mix.Project

  def project do
    [
      app: :eclipse,
      version: "0.1.0",
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      test_coverage: [
        # RanchTransport is a thin :ranch_tcp delegation — tested end-to-end via
        # integration tests but excluded from line-coverage thresholds because
        # its callbacks are only exercised when a Ranch acceptor hands off a real
        # socket, which requires the full application stack.
        # Application is OTP entrypoint glue (supervision tree wiring, optional
        # distributed node startup) — not unit-testable in isolation.
        ignore_modules: [
          Eclipse.RanchTransport,
          Eclipse.Application,
          Mix.Tasks.Eclipse.Start,
          Mix.Tasks.Eclipse.Connect,
          Eclipse.TestPlugin.StateRetainer
        ],
        threshold: 90
      ],
      dialyzer: [
        plt_core_path: "priv/plts",
        plt_file: {:no_warn, "priv/plts/project.plt"},
        ignore_warnings: ".dialyzer_ignore.exs"
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Eclipse.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:ranch, "~> 2.2"},
      {:jason, "~> 1.4"},
      {:toml_elixir, "~> 3.1"},
      {:nimble_options, "~> 1.1"},
      {:stream_data, "~> 1.3", only: [:test, :dev]},
      {:mox, "~> 1.2", only: :test},
      {:dialyxir, "~> 1.4", only: [:dev], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end
end
