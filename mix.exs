defmodule Eclipse.MixProject do
  use Mix.Project

  def project do
    [
      app: :eclipse,
      version: "0.1.0",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      test_coverage: [
        # RanchTransport is a thin :ranch_tcp delegation — tested end-to-end via
        # integration tests but excluded from line-coverage thresholds because
        # its callbacks are only exercised when a Ranch acceptor hands off a real
        # socket, which requires the full application stack.
        ignore_modules: [Eclipse.RanchTransport],
        threshold: 90
      ],
      dialyzer: [
        plt_core_path: "priv/plts",
        plt_file: {:no_warn, "priv/plts/project.plt"}
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Eclipse.Application, []}
    ]
  end

  defp deps do
    [
      {:ranch, "~> 2.2"},
      {:jason, "~> 1.4"},
      {:stream_data, "~> 1.3", only: [:test, :dev]},
      {:mox, "~> 1.2", only: :test},
      {:dialyxir, "~> 1.4", only: [:dev], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end
end
