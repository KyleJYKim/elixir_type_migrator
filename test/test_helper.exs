# Tests tagged :fork compile a project with the gldubc/elixir fork; they run
# only when TYPE_MIGRATOR_ELIXIR_BIN points at its bin/ directory.
exclude = if System.get_env("TYPE_MIGRATOR_ELIXIR_BIN"), do: [], else: [:fork]
ExUnit.start(exclude: exclude, capture_log: true)

# The service tests send many requests from 127.0.0.1; rate-limit tests pass
# their own limits.
Application.put_env(:elixir_type_migrator, :requests, 1_000_000)
