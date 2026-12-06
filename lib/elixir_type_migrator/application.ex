defmodule ElixirTypeMigrator.Application do
  @moduledoc false
  use Application

  # The HTTP service starts only when asked (TYPE_MIGRATOR_SERVE=true), so the
  # mix task, the tests and projects using this as a dependency stay serverless.
  @impl true
  def start(_type, _args) do
    configure_rate_limit()

    server =
      if System.get_env("TYPE_MIGRATOR_SERVE") in ["1", "true"] do
        port = String.to_integer(System.get_env("PORT", "4000"))
        [{Bandit, plug: ElixirTypeMigrator.Service.Router, port: port}]
      else
        []
      end

    children = [ElixirTypeMigrator.Service.RateLimiter.Table | server]

    Supervisor.start_link(children, strategy: :one_for_one, name: ElixirTypeMigrator.Supervisor)
  end

  # TYPE_MIGRATOR_RATE_LIMIT: requests per minute per client for /migrate.
  # TYPE_MIGRATOR_CLIENT_IP_HEADER: the proxy header with the client address.
  defp configure_rate_limit do
    if limit = System.get_env("TYPE_MIGRATOR_RATE_LIMIT") do
      Application.put_env(:elixir_type_migrator, :requests, String.to_integer(limit))
    end

    if header = System.get_env("TYPE_MIGRATOR_CLIENT_IP_HEADER") do
      Application.put_env(:elixir_type_migrator, :client_ip_header, String.downcase(header))
    end
  end
end
