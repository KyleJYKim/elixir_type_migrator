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

  @input_module "ElixirTypeMigrator.Input"

  @doc """
  Translates the `@spec`s of one function given as source text, e.g.
  `"@spec f(integer) :: :ok"`. The text may also define the `@type`s it uses.

  Returns the `@assert_type_form` and the type references the input does not
  define; those are unchecked (`dynamic()` in arguments, their upper bound in
  returns). The text is only parsed, never evaluated.
  """
  @spec translate_spec(String.t()) ::
          {:ok, %{translation: String.t(), unresolved: [String.t()]}} | {:error, String.t()}
  def translate_spec(text) when is_binary(text) do
    with {:ok, body} <- parse_input(text),
         ast =
           {:defmodule, [line: 1],
            [{:__aliases__, [line: 1], [:ElixirTypeMigrator, :Input]}, [do: body]]},
         {:ok, form} <- single_form(ast) do
      {:ok, %{translation: "@assert_type_form " <> form, unresolved: unresolved(body)}}
    end
  end

  defp parse_input(text) do
    case Code.string_to_quoted(text, columns: false) do
      {:ok, ast} ->
        {:ok, ast}

      {:error, {_meta, message, token}} ->
        {:error, "syntax error: #{format_error(message)}#{token}"}
    end
  end

  defp format_error({prefix, suffix}), do: "#{prefix}#{suffix}"
  defp format_error(message), do: to_string(message)

  defp single_form(ast) do
    types = TypeTranslator.process([ast])
    specs = SpecTranslator.process(ast)

    case Emitter.process(:descrize_assert, specs, types) do
      [{_lines, {@input_module, _fun}, form}] -> {:ok, form}
      [] -> {:error, "no @spec found"}
      [_ | _] -> {:error, "expected the @specs of one function"}
    end
  rescue
    e -> {:error, "cannot translate: " <> Exception.message(e)}
  end

  # Types a spec may name without defining them.
  @builtin ~w(any arity as_boolean atom binary bitstring boolean byte char charlist
    dynamic float fun function identifier integer iodata iolist keyword list
    map maybe_improper_list mfa module neg_integer no_return node non_neg_integer
    none nonempty_binary nonempty_bitstring nonempty_charlist nonempty_improper_list
    nonempty_list nonempty_maybe_improper_list number pid port pos_integer reference
    struct term timeout tuple optional required)a

  # Type references the input names but does not define, e.g. "Keyword.t()".
  # Walks only type positions: spec arguments (minus `name ::` labels), returns
  # and guard bounds, and @type bodies.
  defp unresolved(body) do
    attrs = for {:@, _, [{kind, _, [arg]}]} <- block(body), do: {kind, arg}

    defined =
      for {kind, {:"::", _, [{name, _, _}, _]}} <- attrs,
          kind in [:type, :typep, :opaque],
          into: MapSet.new(),
          do: name

    attrs
    |> Enum.flat_map(fn
      {:spec, spec} ->
        spec_types(spec)

      {kind, {:"::", _, [{_name, _, params}, type]}} when kind in [:type, :typep, :opaque] ->
        [{type, params |> List.wrap() |> Enum.map(&elem(&1, 0))}]

      _ ->
        []
    end)
    |> Enum.flat_map(fn {type, vars} -> refs(type, vars) end)
    |> Enum.reject(
      &(match?({:local, name} when is_atom(name), &1) and MapSet.member?(defined, elem(&1, 1)))
    )
    |> Enum.map(fn
      {:local, name} -> "#{name}()"
      ref -> ref
    end)
    |> Enum.uniq()
  end

  defp block({:__block__, _, exprs}), do: exprs
  defp block(expr), do: [expr]

  # [{type, type_variables_in_scope}]
  defp spec_types({:when, _, [spec, guards]}) do
    vars = if Keyword.keyword?(guards), do: Keyword.keys(guards), else: []
    bounds = if Keyword.keyword?(guards), do: Keyword.values(guards), else: []
    Enum.map(spec_types(spec) ++ Enum.map(bounds, &{&1, []}), fn {t, v} -> {t, v ++ vars} end)
  end

  defp spec_types({:"::", _, [{_name, _, args}, return]}) do
    args = args |> List.wrap() |> Enum.map(&unlabel/1)
    Enum.map([return | args], &{&1, []})
  end

  defp spec_types(_), do: []

  # `msg :: term` labels an argument; only `term` is a type.
  defp unlabel({:"::", _, [{name, _, ctx}, type]}) when is_atom(name) and is_atom(ctx), do: type
  defp unlabel(type), do: type

  defp refs(type, vars) do
    {_, acc} =
      Macro.prewalk(type, [], fn
        # Remote type: Mod.t() or :mod.t(); do not descend into the call target.
        {{:., _, [mod, name]}, _, args}, acc when is_atom(name) and is_list(args) ->
          {{:__block__, [], args}, [Macro.to_string(mod) <> ".#{name}()" | acc]}

        # Local type, with or without parentheses.
        {name, _, args} = node, acc
        when is_atom(name) and (is_list(args) or is_atom(args)) ->
          cond do
            is_list(args) and Macro.operator?(name, length(args)) -> {node, acc}
            name in [:{}, :%{}, :%, :<<>>, :->, :__block__, :__aliases__, :...] -> {node, acc}
            name in @builtin or name in vars -> {node, acc}
            # `_` is a type wildcard; a bare `x` with a context is a variable-shaped name.
            name == :_ -> {node, acc}
            true -> {node, [{:local, name} | acc]}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(acc)
  end
end
