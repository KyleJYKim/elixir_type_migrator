defmodule ElixirTypeMigrator.RateLimiterTest do
  use ExUnit.Case, async: true
  import Plug.Test
  import Plug.Conn

  alias ElixirTypeMigrator.Service.RateLimiter

  # Each test uses its own client address, so their counts never mix.
  defp ip, do: {10, 0, rem(System.unique_integer([:positive]), 250), 1}

  defp request(ip, opts, path \\ "/migrate", headers \\ []) do
    conn = conn(:post, path, "{}") |> Map.put(:remote_ip, ip)

    headers
    |> Enum.reduce(conn, fn {k, v}, c -> put_req_header(c, k, v) end)
    |> RateLimiter.call(RateLimiter.init(opts))
  end

  test "allows the limit, then answers 429 with retry-after" do
    ip = ip()
    opts = [requests: 3, window_ms: 60_000]

    for _ <- 1..3, do: refute(request(ip, opts).halted)

    conn = request(ip, opts)
    assert conn.halted
    assert conn.status == 429
    assert [retry_after] = get_resp_header(conn, "retry-after")
    assert String.to_integer(retry_after) in 1..60

    assert Jason.decode!(conn.resp_body) == %{
             "error" => "rate limit exceeded: at most 3 requests per 60 s"
           }
  end

  test "counts each client separately" do
    opts = [requests: 1, window_ms: 60_000]
    {a, b} = {ip(), ip()}

    refute request(a, opts).halted
    assert request(a, opts).halted
    refute request(b, opts).halted
  end

  test "allows requests again in the next window" do
    ip = ip()
    opts = [requests: 1, window_ms: 50]

    refute request(ip, opts).halted
    Process.sleep(110)
    refute request(ip, opts).halted
  end

  test "limits only POST /migrate" do
    ip = ip()
    opts = [requests: 0, window_ms: 60_000]

    assert request(ip, opts).status == 429
    refute request(ip, opts, "/health").halted
  end

  test "behind a proxy, uses the last address in the configured header" do
    conn =
      conn(:post, "/migrate")
      |> put_req_header("x-forwarded-for", "6.6.6.6, 203.0.113.7")

    assert RateLimiter.client_ip(conn, "x-forwarded-for") == "203.0.113.7"
    assert RateLimiter.client_ip(conn, nil) == "127.0.0.1"
    assert RateLimiter.client_ip(conn, "fly-client-ip") == "127.0.0.1"

    # A spoofed leftmost entry does not get a client a fresh count.
    opts = [requests: 1, window_ms: 60_000, client_ip_header: "x-forwarded-for"]
    real = "198.51.100.#{rem(System.unique_integer([:positive]), 250)}"

    refute request(ip(), opts, "/migrate", [{"x-forwarded-for", "1.1.1.1, #{real}"}]).halted
    assert request(ip(), opts, "/migrate", [{"x-forwarded-for", "2.2.2.2, #{real}"}]).halted
  end
end

defmodule ElixirTypeMigrator.RateLimiterRouterTest do
  # Changes application env, so not async.
  use ExUnit.Case, async: false
  import Plug.Test

  alias ElixirTypeMigrator.Service.Router

  test "the router limits /migrate before parsing the body" do
    Application.put_env(:elixir_type_migrator, :requests, 1)
    on_exit(fn -> Application.put_env(:elixir_type_migrator, :requests, 1_000_000) end)

    post = fn ->
      conn(:post, "/migrate", "not json")
      |> Map.put(:remote_ip, {192, 0, 2, 9})
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Router.call(Router.init([]))
    end

    # The first request is let through and fails on the body...
    assert_raise Plug.Parsers.ParseError, post
    # ...the second is refused before the body is read.
    assert post.().status == 429
  end
end
