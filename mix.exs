defmodule ElixirTypeMigrator.MixProject do
  use Mix.Project

  def project do
    [
      app: :elixir_type_migrator,
      version: "0.1.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      test_ignore_filters: [~r"^test/fixtures/"]
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp deps do
    []
  end
end
