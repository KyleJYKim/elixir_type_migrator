defmodule ElixirTypeMigrator.Service.Router do
  @moduledoc """
  The migrate service: `POST /migrate` translates TypeSpecs to Elixir Types,
  `GET /health` reports liveness, and `GET /` serves a web page for trying it.
  Translation only; nothing is compiled.

      POST /migrate
      {"items": [{"id": "Mod.fun/2", "spec": "@spec fun(integer, Keyword.t()) :: term"}]}

      200
      {"translator_version": "1.0.0", "items": [{"id": "Mod.fun/2",
        "translation": "@assert_type_form (integer(), dynamic() -> term())",
        "unresolved": ["Keyword.t()"], "latency_ms": 4}]}

  An item that cannot be translated carries `"error"` instead of `"translation"`.
  A malformed request gets 400 with `{"error": ...}`; a client over the rate
  limit gets 429 (see `ElixirTypeMigrator.Service.RateLimiter`). When the VM's atom table
  is nearly full, `/migrate` answers 503 rather than risk the node.
  """

  use Plug.Router
  use Plug.ErrorHandler
  require Logger

  @max_items 50
  @max_spec_bytes 4_000
  @item_timeout_ms 2_000
  # Fraction of the atom table above which /migrate refuses work (app env
  # :atom_ceiling). Atoms are never collected and a full table kills the VM;
  # translate_spec bounds the atoms it creates, this is the backstop.
  @atom_ceiling 0.9

  plug(Plug.Logger)
  plug(:security_headers)

  # The web UI: GET / serves index.html; its CSS and JS come from priv/static.
  plug(Plug.Static,
    at: "/",
    from: {:elixir_type_migrator, "priv/static"},
    only: ~w(app.css app.js),
    cache_control_for_etags: "public, max-age=300"
  )

  # Before body parsing, so a limited client costs no JSON decoding.
  plug(ElixirTypeMigrator.Service.RateLimiter)
  plug(:match)
  plug(Plug.Parsers, parsers: [:json], json_decoder: Jason, length: 256_000)
  plug(:dispatch)

  get "/" do
    conn
    |> put_resp_content_type("text/html")
    |> send_file(200, Application.app_dir(:elixir_type_migrator, "priv/static/index.html"))
  end

  get "/health" do
    send_json(conn, 200, %{status: "ok", translator_version: version()})
  end

  post "/migrate" do
    cond do
      atoms_nearly_full?() ->
        send_json(conn, 503, %{error: "service temporarily unavailable"})

      true ->
        migrate_items(conn)
    end
  end

  match _ do
    send_json(conn, 404, %{error: "not found"})
  end

  defp atoms_nearly_full? do
    ceiling = Application.get_env(:elixir_type_migrator, :atom_ceiling, @atom_ceiling)
    :erlang.system_info(:atom_count) > ceiling * :erlang.system_info(:atom_limit)
  end

  defp migrate_items(conn) do
    case validate(conn.body_params) do
      {:ok, items} ->
        send_json(conn, 200, %{translator_version: version(), items: Enum.map(items, &migrate/1)})

      {:error, reason} ->
        send_json(conn, 400, %{error: reason})
    end
  end

  defp validate(%{"items" => items}) when is_list(items) do
    cond do
      items == [] ->
        {:error, "items must not be empty"}

      length(items) > @max_items ->
        {:error, "at most #{@max_items} items per request"}

      bad = Enum.find(items, &(not valid_item?(&1))) ->
        {:error,
         "each item needs a string \"id\" and a string \"spec\" of at most " <>
           "#{@max_spec_bytes} bytes; got #{inspect(bad, limit: 5, printable_limit: 80)}"}

      true ->
        {:ok, items}
    end
  end

  defp validate(_), do: {:error, ~s(expected a JSON object with an "items" list)}

  defp valid_item?(%{"id" => id, "spec" => spec}),
    do: is_binary(id) and is_binary(spec) and byte_size(spec) <= @max_spec_bytes

  defp valid_item?(_), do: false

  # Each item runs in its own task, so a pathological spec times out alone.
  defp migrate(%{"id" => id, "spec" => spec}) do
    started = System.monotonic_time()
    task = Task.async(fn -> ElixirTypeMigrator.translate_spec(spec) end)

    result =
      case Task.yield(task, @item_timeout_ms) || Task.shutdown(task, :brutal_kill) do
        {:ok, {:ok, %{translation: t, unresolved: u}}} -> %{translation: t, unresolved: u}
        {:ok, {:error, reason}} -> %{error: reason}
        {:exit, _} -> %{error: "translation crashed"}
        nil -> %{error: "translation timed out after #{@item_timeout_ms} ms"}
      end

    latency_ms =
      System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)

    Logger.info("migrate #{inspect(id)} in #{latency_ms} ms")

    Map.merge(%{id: id, latency_ms: latency_ms}, result)
  end

  @impl Plug.ErrorHandler
  def handle_errors(conn, %{reason: reason}) do
    message =
      case reason do
        %Plug.Parsers.ParseError{} -> "request body is not valid JSON"
        %Plug.Parsers.RequestTooLargeError{} -> "request body too large"
        %Plug.Parsers.UnsupportedMediaTypeError{} -> "expected content-type application/json"
        _ -> "internal error"
      end

    send_json(conn, conn.status, %{error: message})
  end

  # The page loads only its own CSS and JS and talks only to this origin.
  @csp "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; " <>
         "img-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"

  defp security_headers(conn, _opts) do
    conn
    |> put_resp_header("content-security-policy", @csp)
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("referrer-policy", "no-referrer")
  end

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  defp version, do: Application.spec(:elixir_type_migrator, :vsn) |> to_string()
end
