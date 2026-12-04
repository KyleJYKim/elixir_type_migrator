defmodule ElixirTypeMigrator.Service.Router do
  @moduledoc """
  The migrate service: `POST /migrate` translates TypeSpecs to Elixir Types,
  `GET /health` reports liveness. Translation only; nothing is compiled.

      POST /migrate
      {"items": [{"id": "Mod.fun/2", "spec": "@spec fun(integer, Keyword.t()) :: term"}]}

      200
      {"translator_version": "0.1.0", "items": [{"id": "Mod.fun/2",
        "translation": "@assert_type_form (integer(), dynamic() -> term())",
        "unresolved": ["Keyword.t()"], "latency_ms": 4}]}

  An item that cannot be translated carries `"error"` instead of `"translation"`.
  A malformed request gets 400 with `{"error": ...}`.
  """

  use Plug.Router
  use Plug.ErrorHandler
  require Logger

  @max_items 50
  @max_spec_bytes 4_000
  @item_timeout_ms 2_000

  plug(Plug.Logger)
  plug(:match)
  plug(Plug.Parsers, parsers: [:json], json_decoder: Jason, length: 256_000)
  plug(:dispatch)

  get "/health" do
    send_json(conn, 200, %{status: "ok", translator_version: version()})
  end

  post "/migrate" do
    case validate(conn.body_params) do
      {:ok, items} ->
        send_json(conn, 200, %{translator_version: version(), items: Enum.map(items, &migrate/1)})

      {:error, reason} ->
        send_json(conn, 400, %{error: reason})
    end
  end

  match _ do
    send_json(conn, 404, %{error: "not found"})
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

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  defp version, do: Application.spec(:elixir_type_migrator, :vsn) |> to_string()
end
