defmodule ElixirTypeMigrator.Application do
  @moduledoc false
  use Application

  # The HTTP service starts only when asked (TYPE_MIGRATOR_SERVE=true), so the
  # mix task, the tests and projects using this as a dependency stay serverless.
  @impl true
  def start(_type, _args) do
    children =
      if System.get_env("TYPE_MIGRATOR_SERVE") in ["1", "true"] do
        port = String.to_integer(System.get_env("PORT", "4000"))
        [{Bandit, plug: ElixirTypeMigrator.Service.Router, port: port}]
      else
        []
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: ElixirTypeMigrator.Supervisor)
  end
end
