defmodule ElixirTypeMigrator.Service.RateLimiter do
  @moduledoc """
  Per-client rate limit for `POST /migrate`: at most `requests` per
  `window_ms` from one IP address, counted in fixed windows. A client over the
  limit gets 429 with a `retry-after` header; other routes are not limited.

  Counts live in an ETS table owned by `RateLimiter.Table`, which also drops
  expired windows, so memory stays bounded by the number of active clients.

  Options (`plug RateLimiter, …`, or the app env of the same names):
    * `:requests` - requests allowed per window (default #{30})
    * `:window_ms` - window length (default 60_000)
    * `:client_ip_header` - when the service runs behind a proxy, the request
      header holding the client's address, e.g. `"fly-client-ip"` or
      `"x-forwarded-for"` (its last entry is used: the one the proxy added).
      Without it the peer address is used, which behind a proxy is the proxy's.
  """

  @behaviour Plug

  import Plug.Conn

  alias ElixirTypeMigrator.Service.RateLimiter.Table

  @defaults [requests: 30, window_ms: 60_000, client_ip_header: nil]

  ## Plug

  @impl Plug
  def init(opts) when is_list(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{method: "POST", path_info: ["migrate"]} = conn, opts) do
    opts = Keyword.merge(config(), opts)
    requests = Keyword.fetch!(opts, :requests)
    window_ms = Keyword.fetch!(opts, :window_ms)

    case hit(client_ip(conn, opts[:client_ip_header]), requests, window_ms) do
      :ok ->
        conn

      {:limited, retry_after_ms} ->
        seconds = max(div(retry_after_ms + 999, 1000), 1)

        body =
          Jason.encode!(%{
            error:
              "rate limit exceeded: at most #{requests} requests per #{div(window_ms, 1000)} s"
          })

        conn
        |> put_resp_header("retry-after", Integer.to_string(seconds))
        |> put_resp_content_type("application/json")
        |> send_resp(429, body)
        |> halt()
    end
  end

  def call(conn, _opts), do: conn

  defp config do
    Keyword.new(@defaults, fn {key, default} ->
      {key, Application.get_env(:elixir_type_migrator, key, default)}
    end)
  end

  # Counts one request in the client's current window.
  defp hit(ip, requests, window_ms) do
    now = System.monotonic_time(:millisecond)
    window = Integer.floor_div(now, window_ms)
    expires_at = (window + 1) * window_ms
    key = {ip, window_ms, window}

    count = :ets.update_counter(Table, key, {2, 1}, {key, 0, expires_at})

    if count <= requests, do: :ok, else: {:limited, expires_at - now}
  end

  @doc false
  def client_ip(conn, nil), do: format_ip(conn.remote_ip)

  def client_ip(conn, header) do
    case get_req_header(conn, header) do
      [] ->
        format_ip(conn.remote_ip)

      values ->
        values
        |> Enum.join(",")
        |> String.split(",")
        |> List.last()
        |> String.trim()
    end
  end

  defp format_ip(ip) when is_tuple(ip), do: ip |> :inet.ntoa() |> to_string()
  defp format_ip(ip), do: inspect(ip)
end

defmodule ElixirTypeMigrator.Service.RateLimiter.Table do
  @moduledoc false
  # Owns the rate limiter's ETS table and drops expired windows every 10 s.
  use GenServer

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    :ets.new(__MODULE__, [:named_table, :public, :set, write_concurrency: true])
    schedule_sweep()
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    now = System.monotonic_time(:millisecond)
    # Rows are {key, count, expires_at}.
    :ets.select_delete(__MODULE__, [{{:_, :_, :"$1"}, [{:<, :"$1", now}], [true]}])
    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, 10_000)
end
