defmodule ElixirTypeMigrator do
  @moduledoc """
  Translates a project's TypeSpecs into Elixir Types and checks the project
  against them. Ties the layers together: Source → TypeTable → Translator →
  Emitter → Checker.
  """

  alias ElixirTypeMigrator.{Checker, Emitter, Source}
  alias ElixirTypeMigrator.Translator.{SpecTranslator, TypeTranslator}

  @doc """
  Translates every `@spec` in the project's first-party `.ex` files.

  Returns one annotation per function, located at its first `@spec` line, with
  the file path relative to `project_dir`.
  """
  @spec annotations(Path.t()) :: [Checker.annotation()]
  def annotations(project_dir) do
    project_dir = Path.expand(project_dir)

    types =
      project_dir
      |> Source.discover_files(include_deps: true)
      |> Source.read_all()
      |> TypeTranslator.process()

    project_dir
    |> Source.discover_files()
    |> Enum.flat_map(fn path ->
      case Source.read(path) do
        {:ok, ast} -> annotations_for(ast, types, Path.relative_to(path, project_dir))
        :error -> []
      end
    end)
  end

  defp annotations_for(ast, types, file) do
    ast
    |> SpecTranslator.process()
    |> then(&Emitter.process(:descrize_assert, &1, types))
    |> Enum.map(fn {lines, {module, function}, form} ->
      %{file: file, line: Enum.min(lines), module: module, function: function, form: form}
    end)
  end

  @doc """
  Translates the project's specs and checks the project against them.
  See `ElixirTypeMigrator.Checker.check/3` for the options.
  """
  @spec migrate(Path.t(), keyword()) ::
          {:ok, [Checker.annotation()], [Checker.warning()]} | {:error, String.t(), String.t()}
  def migrate(project_dir, opts \\ []) do
    annotations = annotations(project_dir)

    with {:ok, warnings} <- Checker.check(project_dir, annotations, opts) do
      {:ok, annotations, warnings}
    end
  end
end
