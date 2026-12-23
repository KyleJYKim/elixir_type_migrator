defmodule ElixirTypeMigrator.Source.Beam do
  @moduledoc """
  v3 Source: reads `@type`s and `@spec`s from compiled `.beam` files instead
  of source text (SPEC §6).

  Each module becomes a synthetic module AST holding only its type and spec
  attributes, in the shape the source parser produces, so the Translator and
  Emitter are unchanged. Spec attributes keep the line they were written on,
  so annotations can still be placed in the source file.

  Beams are read as files, never loaded. Types are available only when the
  module was compiled with `debug_info` (Mix's default).
  """

  require Logger

  @typedoc "A module's synthetic AST and the source file it was compiled from."
  @type module_ast :: %{module: module(), source: Path.t() | nil, ast: Macro.t()}

  @doc "Every `.beam` file under the given `ebin` directories."
  @spec beam_files([Path.t()]) :: [Path.t()]
  def beam_files(ebin_dirs) do
    ebin_dirs
    |> Enum.flat_map(&Path.wildcard(Path.join(&1, "*.beam")))
    |> Enum.sort()
  end

  @doc """
  Reads the beams at `paths`. Modules without typespec debug info are
  skipped and logged.
  """
  @spec read_all([Path.t()]) :: [module_ast()]
  def read_all(paths), do: Enum.flat_map(paths, &read/1)

  @doc false
  @spec read(Path.t()) :: [module_ast()]
  def read(path) do
    binary = File.read!(path)

    with {:ok, {module, _}} <- :beam_lib.chunks(binary, []),
         {:ok, types} <- Code.Typespec.fetch_types(binary),
         {:ok, specs} <- Code.Typespec.fetch_specs(binary) do
      attrs = type_attrs(types) ++ spec_attrs(specs)
      [%{module: module, source: source(binary), ast: module_ast(module, attrs)}]
    else
      _ ->
        Logger.debug("No typespecs in #{path} (compiled without debug_info?)")
        []
    end
  end

  defp type_attrs(types) do
    for {kind, type} <- types do
      quoted = type |> Code.Typespec.type_to_quoted() |> normalize()
      attr(kind, line(quoted), quoted)
    end
  end

  # Specs in source order, so multi-clause specs keep their order.
  defp spec_attrs(specs) do
    specs
    |> Enum.flat_map(fn {{name, _arity}, clauses} ->
      for clause <- clauses do
        quoted = name |> Code.Typespec.spec_to_quoted(clause) |> normalize()
        attr(:spec, line(quoted), quoted)
      end
    end)
    |> Enum.sort_by(fn {:@, meta, _} -> meta[:line] end)
  end

  defp attr(kind, line, quoted), do: {:@, [line: line], [{kind, [line: line], [quoted]}]}

  defp line({_, meta, _}) when is_list(meta), do: Keyword.get(meta, :line, 0)
  defp line(_), do: 0

  defp module_ast(module, attrs) do
    {:defmodule, [line: 1], [alias_node(module), [do: {:__block__, [], attrs}]]}
  end

  # Elixir modules become `{:__aliases__, _, [:Foo, :Bar]}`; Erlang modules a
  # one-segment alias of their name (the TypeTable keys them as "gen_server").
  defp alias_node(module) do
    case Atom.to_string(module) do
      "Elixir." <> name ->
        {:__aliases__, [], name |> String.split(".") |> Enum.map(&String.to_atom/1)}

      name ->
        {:__aliases__, [], [String.to_atom(name)]}
    end
  end

  defp source(binary) do
    with {:ok, {_, [compile_info: info]}} <- :beam_lib.chunks(binary, [:compile_info]),
         source when is_list(source) <- info[:source] do
      List.to_string(source)
    else
      _ -> nil
    end
  end

  @doc """
  Rewrites quoted typespecs from `Code.Typespec` into the shape the source
  parser gives: Elixir module atoms in remote types and structs become
  `__aliases__` nodes, and 2-tuples written as `{:{}, _, [a, b]}` become
  `{a, b}`.
  """
  @spec normalize(Macro.t()) :: Macro.t()
  def normalize(quoted) do
    Macro.prewalk(quoted, fn
      {{:., dot_meta, [module, name]}, meta, args} when is_atom(module) ->
        {{:., dot_meta, [elixir_alias(module), name]}, meta, args}

      {:%, meta, [module, map]} when is_atom(module) ->
        {:%, meta, [elixir_alias(module), map]}

      {:{}, _meta, [a, b]} ->
        {a, b}

      node ->
        node
    end)
  end

  # Erlang modules stay bare atoms, as in source (`:inet.port_number()`).
  defp elixir_alias(module) do
    case Atom.to_string(module) do
      "Elixir." <> _ -> alias_node(module)
      _ -> module
    end
  end
end
