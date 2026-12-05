defmodule ElixirTypeMigrator.MixProject do
  use Mix.Project

  def project do
    [
      app: :elixir_type_migrator,
      version: "1.0.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      test_ignore_filters: [~r"^test/fixtures/"]
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {ElixirTypeMigrator.Application, []}]
  end

  defp deps do
    [
      {:plug, "~> 1.16"},
      {:bandit, "~> 1.5"},
      {:jason, "~> 1.4"}
    ]
  end
end
