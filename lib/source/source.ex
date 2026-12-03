defmodule ElixirTypeMigrator.Source do
  @moduledoc """
  Source layer: finds a project's `.ex` files and parses them into ASTs.

  This is the only layer that reads the project's source. It hands the next
  layers ASTs, never file paths, so a `.beam` reader (v3) can replace it
  without changing anything downstream.
  """

  require Logger

  @ignored_dirs ~w(deps _build test tmp vendor examples example test_fixtures integration_test installer)

  @doc """
  Lists the `.ex` files under `root`.

  Options:
    * `:include_deps` - also list `deps/` sources (default `false`). Type
      discovery wants them so remote types resolve; spec discovery does not,
      so only first-party specs are translated.
  """
  @spec discover_files(Path.t(), keyword()) :: [Path.t()]
  def discover_files(root, opts \\ []) do
    ignored =
      if Keyword.get(opts, :include_deps, false),
        do: @ignored_dirs -- ["deps"],
        else: @ignored_dirs

    root
    |> Path.join("**/*.ex")
    |> Path.wildcard()
    |> Enum.reject(fn path ->
      path |> Path.relative_to(root) |> Path.split() |> Enum.any?(&(&1 in ignored))
    end)
    |> Enum.sort()
  end

  @doc """
  Reads and parses one file. Returns `:error` (and logs why) for a file
  that cannot be read or parsed, so one bad file never aborts a run.
  """
  @spec read(Path.t()) :: {:ok, Macro.t()} | :error
  def read(path) do
    with {:ok, source} <- read_file(path) do
      parse(source, path)
    end
  end

  @doc "Parses source text. `label` names it in log messages."
  @spec parse(String.t(), String.t()) :: {:ok, Macro.t()} | :error
  def parse(source, label \\ "nofile") do
    {:ok, Code.string_to_quoted!(source)}
  rescue
    e in [SyntaxError, TokenMissingError, MismatchedDelimiterError] ->
      Logger.warning("Skipping #{label}: #{e.description}")
      :error
  end

  @doc "Reads and parses each file, dropping the ones that fail."
  @spec read_all([Path.t()]) :: [Macro.t()]
  def read_all(paths) do
    Enum.flat_map(paths, fn path ->
      case read(path) do
        {:ok, ast} -> [ast]
        :error -> []
      end
    end)
  end

  defp read_file(path) do
    case File.read(path) do
      {:ok, source} ->
        {:ok, source}

      {:error, reason} ->
        Logger.warning("Skipping #{path}: #{:file.format_error(reason)}")
        :error
    end
  end
end
