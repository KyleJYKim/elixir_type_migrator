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
  Reads the modules in `seeds` plus every module their types refer to,
  transitively, found among the `.beam` files of `ebin_dirs` (e.g. deps,
  Elixir and OTP). Only referenced modules are read, which keeps the type
  table small: the translator expands every type it is given.
  """
  @spec read_closure([module_ast()], [Path.t()]) :: [module_ast()]
  def read_closure(seeds, ebin_dirs) do
    index = Map.new(beam_files(ebin_dirs), &{module_name(&1), &1})
    seen = MapSet.new(seeds, & &1.module)
    closure(seeds, seeds, seen, index)
  end

  defp closure([], acc, _seen, _index), do: acc

  defp closure(frontier, acc, seen, index) do
    wanted =
      frontier
      |> Enum.flat_map(&references(&1.ast))
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(seen, &1))

    seen = Enum.into(wanted, seen)
    found = wanted |> Enum.flat_map(&List.wrap(index[&1])) |> read_all()
    closure(found, acc ++ found, seen, index)
  end

  # Modules named in remote types (`Mod.t()`, `:mod.t()`) and structs.
  defp references(ast) do
    {_, refs} =
      Macro.prewalk(ast, [], fn
        {{:., _, [mod, _name]}, _, _} = node, acc -> {node, [to_module(mod) | acc]}
        {:%, _, [mod, _]} = node, acc -> {node, [to_module(mod) | acc]}
        node, acc -> {node, acc}
      end)

    Enum.reject(refs, &is_nil/1)
  end

  defp to_module({:__aliases__, _, parts}) when is_list(parts) do
    if Enum.all?(parts, &is_atom/1), do: Module.concat(parts), else: nil
  end

  defp to_module(mod) when is_atom(mod), do: mod
  defp to_module(_), do: nil

  # "Elixir.Foo.Bar.beam" -> Foo.Bar; "gen_server.beam" -> :gen_server.
  # Only names of beams that exist on disk become atoms.
  defp module_name(path), do: path |> Path.basename(".beam") |> String.to_atom()

  @doc """
  Reads the beams at `paths`. Modules without typespec debug info are
  skipped and logged.
  """
  @spec read_all([Path.t()]) :: [module_ast()]
  def read_all(paths), do: Enum.flat_map(paths, &read/1)

  @doc false
  @spec read(Path.t()) :: [module_ast()]
  def read(path) do
    do_read(path, File.read!(path))
  rescue
    e ->
      Logger.debug("Skipping #{path}: #{Exception.message(e)}")
      []
  end

  defp do_read(path, binary) do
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
    |> Enum.flat_map(fn
      {{name, _arity}, clauses} ->
        for clause <- clauses do
          quoted =
            name
            |> Code.Typespec.spec_to_quoted(clause)
            |> normalize()
            |> restore_type_variables()

          attr(:spec, line(quoted), quoted)
        end

      # An Erlang module may spec another module's function: not its own.
      {{_module, _name, _arity}, _clauses} ->
        []
    end)
    |> Enum.sort_by(fn {:@, meta, _} -> meta[:line] end)
  end

  @doc """
  Puts back `var` constraints that `Code.Typespec.spec_to_quoted/2` misses.

  The compiler stores type variables as their own nodes and keeps no `var`
  constraint (it carries no information there); `spec_to_quoted/2` adds
  `name: var` back for every variable it finds. Its `collect_vars/1` has no
  clause for local types, though, so a variable used only as a local type's
  parameter (`@spec f(t(d)) :: t(d) when d: var`) comes back bare, without its
  constraint: `f(t(d)) :: t(d)`, which does not compile as Elixir. Seen on
  Elixir 1.19.5, 1.20.5 and 1.21.0-dev.

  In a quoted beam spec a local type always has an argument list (`t()`), so
  every bare, unconstrained name is a type variable and gets `name: var`. A
  constraint already present is kept, so this is a no-op once
  `spec_to_quoted/2` restores these itself.
  """
  @spec restore_type_variables(Macro.t()) :: Macro.t()
  def restore_type_variables({:when, meta, [spec, constraints]}) do
    case free_variables(spec, constraints) do
      [] -> {:when, meta, [spec, constraints]}
      vars -> {:when, meta, [spec, constraints ++ var_constraints(vars)]}
    end
  end

  # The new `when` node takes the spec's meta, so the spec keeps its line.
  def restore_type_variables({_, meta, _} = spec) do
    case free_variables(spec, []) do
      [] -> spec
      vars -> {:when, meta, [spec, var_constraints(vars)]}
    end
  end

  defp free_variables(spec, constraints) do
    {_, vars} =
      Macro.prewalk([spec | Keyword.values(constraints)], [], fn
        {name, _, context} = node, acc when is_atom(name) and is_atom(context) ->
          {node, [name | acc]}

        node, acc ->
          {node, acc}
      end)

    vars
    |> Enum.reverse()
    |> Enum.uniq()
    |> Enum.reject(&(&1 in [:_, :...] or Keyword.has_key?(constraints, &1)))
  end

  defp var_constraints(vars), do: Enum.map(vars, &{&1, {:var, [], nil}})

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
