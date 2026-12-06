defmodule ElixirTypeMigrator.ServiceTest do
  use ExUnit.Case, async: true
  import Plug.Test
  import Plug.Conn

  alias ElixirTypeMigrator.Service.Router

  defp post_json(body) do
    conn(:post, "/migrate", Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> Router.call(Router.init([]))
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)

  describe "web UI" do
    test "GET / serves the page with a strict content security policy" do
      conn = conn(:get, "/") |> Router.call(Router.init([]))

      assert conn.status == 200
      assert ["text/html" <> _] = get_resp_header(conn, "content-type")
      assert conn.resp_body =~ ~s(<textarea id="spec")
      assert [csp] = get_resp_header(conn, "content-security-policy")
      assert csp =~ "script-src 'self'"
      refute csp =~ "unsafe-inline"
    end

    test "serves its CSS and JS, and nothing else from priv" do
      for {path, type} <- [{"/app.js", "text/javascript"}, {"/app.css", "text/css"}] do
        conn = conn(:get, path) |> Router.call(Router.init([]))
        assert conn.status == 200, path
        assert [content_type] = get_resp_header(conn, "content-type")
        assert content_type =~ type
      end

      assert conn(:get, "/index.html") |> Router.call(Router.init([])) |> Map.get(:status) == 404
    end
  end

  test "GET /health" do
    conn = conn(:get, "/health") |> Router.call(Router.init([]))
    assert conn.status == 200
    assert %{"status" => "ok", "translator_version" => _} = json(conn)
  end

  test "POST /migrate returns the SPEC §2 contract" do
    conn =
      post_json(%{items: [%{id: "Mod.fun/2", spec: "@spec fun(integer, Keyword.t()) :: term"}]})

    assert conn.status == 200

    assert %{
             "translator_version" => _,
             "items" => [
               %{
                 "id" => "Mod.fun/2",
                 "translation" => "@assert_type_form (integer(), dynamic() -> term())",
                 "unresolved" => ["Keyword.t()"],
                 "latency_ms" => latency
               }
             ]
           } = json(conn)

    assert is_integer(latency)
  end

  test "an item that cannot be translated carries an error; the others still translate" do
    conn =
      post_json(%{
        items: [
          %{id: "bad", spec: "@spec f("},
          %{id: "none", spec: "x = 1"},
          %{id: "ok", spec: "@spec f() :: :ok"}
        ]
      })

    assert %{"items" => [bad, none, ok]} = json(conn)
    assert bad["error"] =~ "syntax error"
    assert none["error"] == "no @spec found"
    assert ok["translation"] == "@assert_type_form ( -> :ok)"
  end

  test "rejects malformed requests with 400 and a JSON error" do
    for body <- [%{}, %{items: "x"}, %{items: []}, %{items: [%{id: 1, spec: "x"}]}] do
      conn = post_json(body)
      assert conn.status == 400, inspect(body)
      assert %{"error" => _} = json(conn)
    end

    too_many = for i <- 1..51, do: %{id: "#{i}", spec: "@spec f() :: :ok"}
    assert post_json(%{items: too_many}).status == 400

    too_long = %{id: "x", spec: String.duplicate("a", 4001)}
    assert post_json(%{items: [too_long]}).status == 400
  end

  test "rejects a body that is not JSON with 400 and a JSON error" do
    conn =
      conn(:post, "/migrate", "not json")
      |> put_req_header("content-type", "application/json")

    # Plug.ErrorHandler sends the response, then re-raises.
    assert_raise Plug.Parsers.ParseError, fn -> Router.call(conn, Router.init([])) end
    assert_received {_ref, {400, _headers, body}}
    assert Jason.decode!(body) == %{"error" => "request body is not valid JSON"}
  end
end

defmodule ElixirTypeMigrator.ServiceAtomCeilingTest do
  # Changes application env, so not async.
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn

  alias ElixirTypeMigrator.Service.Router

  test "POST /migrate answers 503 when the atom table is nearly full" do
    Application.put_env(:elixir_type_migrator, :atom_ceiling, 0.0)
    on_exit(fn -> Application.delete_env(:elixir_type_migrator, :atom_ceiling) end)

    conn =
      conn(:post, "/migrate", Jason.encode!(%{items: [%{id: "f", spec: "@spec f() :: :ok"}]}))
      |> put_req_header("content-type", "application/json")
      |> Router.call(Router.init([]))

    assert conn.status == 503
    assert Jason.decode!(conn.resp_body) == %{"error" => "service temporarily unavailable"}
  end
end
