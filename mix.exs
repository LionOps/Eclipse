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
      {:mox, "~> 1.2", only: :test}
    ]
  end
end
