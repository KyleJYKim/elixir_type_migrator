# Tests tagged :fork compile a project with the gldubc/elixir fork; they run
# only when TYPE_MIGRATOR_ELIXIR_BIN points at its bin/ directory.
exclude = if System.get_env("TYPE_MIGRATOR_ELIXIR_BIN"), do: [], else: [:fork]
ExUnit.start(exclude: exclude, capture_log: true)
