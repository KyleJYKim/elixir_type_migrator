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
  the file path relative to `project_dir`. `:gradual` of its `:leaves` type
  leaves are unresolved, so gradual (`dynamic()` in arguments, the upper bound
  in returns).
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
    {specs, defs} = arities(ast)

    ast
    |> SpecTranslator.process()
    |> then(&Emitter.process(:descrize_assert, &1, types))
    |> Enum.map(fn {lines, {module, function}, form, {gradual, leaves}} ->
      %{
        file: file,
        line: Enum.min(lines),
        module: module,
        function: function,
        form: form,
        gradual: gradual,
        leaves: leaves,
        skipped: skip_reason(lines, function, specs, defs)
      }
    end)
  end

  # The annotation goes above the first `def` after the specs, and the fork
  # applies it to that definition's full arity. When no spec has that arity,
  # e.g. `@spec run(t)` over `def run(flow, opts \\\\ [])`, it cannot be placed.
  defp skip_reason(lines, function, specs, defs) do
    spec_arities = lines |> Enum.map(&Map.get(specs, &1)) |> Enum.uniq()
    first = Enum.min(lines)

    def_arity =
      Enum.find_value(defs, fn {line, name, arity} ->
        if line > first and Atom.to_string(name) == function, do: arity
      end)

    cond do
      # Nothing to compare against: place it as before.
      def_arity == nil or nil in spec_arities ->
        nil

      # Specs for several arities, one of them the definition's, are accepted
      # by the fork (e.g. Ecto.Type.dump/2 and dump/3).
      def_arity not in spec_arities ->
        "@spec arity #{Enum.join(spec_arities, "/")} differs from the definition's arity " <>
          "#{def_arity} (default arguments); the fork annotates the full arity only"

      true ->
        nil
    end
  end

  # %{spec_line => arity} and [{def_line, name, arity}] sorted by line.
  defp arities(ast) do
    {_, {specs, defs}} =
      Macro.prewalk(ast, {%{}, []}, fn
        {:@, meta, [{:spec, _, [spec]}]} = node, {specs, defs} ->
          case spec_head(spec) do
            {_name, args} -> {node, {Map.put(specs, meta[:line], length(args)), defs}}
            nil -> {node, {specs, defs}}
          end

        {kind, meta, [head | _]} = node, {specs, defs}
        when kind in [:def, :defp, :defmacro, :defmacrop] ->
          case def_head(head) do
            {name, args} -> {node, {specs, [{meta[:line], name, length(args)} | defs]}}
            nil -> {node, {specs, defs}}
          end

        node, acc ->
          {node, acc}
      end)

    {specs, Enum.sort(defs)}
  end

  defp spec_head({:when, _, [spec, _]}), do: spec_head(spec)
  defp spec_head({:"::", _, [{name, _, args}, _]}) when is_atom(name), do: {name, List.wrap(args)}
  defp spec_head(_), do: nil

  defp def_head({:when, _, [head | _]}), do: def_head(head)
  defp def_head({name, _, args}) when is_atom(name), do: {name, List.wrap(args)}
  defp def_head(_), do: nil

  @doc """
  Sums the gradual (unresolved) type leaves of `annotations`: the share of the
  contracts that the translation could not resolve and left to `dynamic()`.
  """
  @spec gradual_share([Checker.annotation()]) :: %{
          gradual: non_neg_integer(),
          leaves: non_neg_integer(),
          contracts: non_neg_integer(),
          gradual_contracts: non_neg_integer()
        }
  def gradual_share(annotations) do
    %{
      gradual: annotations |> Enum.map(& &1.gradual) |> Enum.sum(),
      leaves: annotations |> Enum.map(& &1.leaves) |> Enum.sum(),
      contracts: length(annotations),
      gradual_contracts: Enum.count(annotations, &(&1.gradual > 0))
    }
  end

  @doc """
  Translates the project's specs and checks the project against them.
  See `ElixirTypeMigrator.Checker.check/3` for the options, plus:

    * `:source` - where specs and types are read from: `:beam` (default, v3:
      the compiled project, so types from dependencies, Elixir and OTP resolve)
      or `:source` (v1: the project's `.ex` files, no build needed to translate)
  """
  @spec migrate(Path.t(), keyword()) ::
          {:ok, [Checker.annotation()], [Checker.warning()]} | {:error, String.t(), String.t()}
  def migrate(project_dir, opts \\ []) do
    case Keyword.get(opts, :source, :beam) do
      :beam ->
        Checker.check_compiled(project_dir, &beam_annotations/1, opts)

      :source ->
        annotations = annotations(project_dir)

        with {:ok, warnings} <- Checker.check(project_dir, annotations, opts) do
          {:ok, annotations, warnings}
        end
    end
  end

  @doc """
  v3: the annotations of a project compiled at `build` (see
  `ElixirTypeMigrator.Checker.check_compiled/3`), read from its `.beam` files.

  The type table holds the project's modules and every module their types
  refer to, from its dependencies, the fork's Elixir and OTP. A contract is
  placed only where the source line really holds its `@spec`; one generated
  by a macro has no such line and is reported as not placed.
  """
  @spec beam_annotations(Checker.build()) :: [Checker.annotation()]
  def beam_annotations(%{work_dir: work_dir, env: env, elixir_bin: elixir_bin}) do
    work_dir = Path.expand(work_dir)
    lib = Path.join([work_dir, "_build", env, "lib"])
    deps = MapSet.new(File.ls(Path.join(work_dir, "deps")) |> elem_or([]))
    ebins = Path.wildcard(Path.join(lib, "*/ebin"))
    own_ebins = Enum.reject(ebins, &MapSet.member?(deps, &1 |> Path.dirname() |> Path.basename()))

    elixir = Path.wildcard(Path.join([elixir_bin, "..", "lib", "*", "ebin"]))
    otp = Path.wildcard(Path.join(:code.root_dir(), "lib/*/ebin"))

    own = own_ebins |> Source.Beam.beam_files() |> Source.Beam.read_all()
    table = Source.Beam.read_closure(own, ebins ++ elixir ++ otp)
    types = TypeTranslator.process(Enum.map(table, & &1.ast))

    roots = Enum.uniq([work_dir, physical_path(work_dir)])
    Enum.flat_map(own, &module_annotations(&1, types, roots))
  end

  # The path with symlinks resolved (macOS: /var/folders is /private/var/folders);
  # the compiler may record either spelling in a beam.
  defp physical_path(dir) do
    case System.cmd("pwd", ["-P"], cd: dir, stderr_to_stdout: true) do
      {path, 0} -> String.trim(path)
      _ -> dir
    end
  end

  defp elem_or({:ok, value}, _default), do: value
  defp elem_or(_, default), do: default

  defp module_annotations(%{source: source, ast: ast}, types, roots) do
    file =
      source &&
        Enum.find_value(roots, fn root ->
          relative = Path.relative_to(source, root)
          if Path.type(relative) == :relative, do: relative
        end)

    with true <- is_binary(file),
         source = Path.join(hd(roots), file),
         {:ok, text} <- File.read(source),
         {:ok, source_ast} <- Source.parse(text, file) do
      lines = String.split(text, "\n")
      {specs, defs} = arities(source_ast)

      ast
      |> SpecTranslator.process()
      |> then(&Emitter.process(:descrize_assert, &1, types))
      # Specs Elixir writes itself, e.g. __impl__/1 for every defimpl.
      |> Enum.reject(fn {_, {_, function}, _, _} -> generated?(function) end)
      |> Enum.map(fn {spec_lines, {module, function}, form, {gradual, leaves}} ->
        line = Enum.min(spec_lines)

        %{
          file: file,
          line: line,
          module: module,
          function: function,
          form: form,
          gradual: gradual,
          leaves: leaves,
          skipped:
            placement_reason(lines, spec_lines, function) ||
              skip_reason(spec_lines, function, specs, defs)
        }
      end)
    else
      # Compiled from outside the project (or no source): nothing to place.
      _ -> []
    end
  end

  defp generated?(function),
    do: String.starts_with?(function, "__") and String.ends_with?(function, "__")

  # Every spec line must hold `@spec function(`: a macro-generated spec points
  # at a line of the module that is not its own.
  defp placement_reason(lines, spec_lines, function) do
    # Not \b: a name may end in ? or !, after which \b never matches.
    pattern = ~r/@spec\s+#{Regex.escape(function)}(?![\w?!])/

    if Enum.all?(spec_lines, &(Enum.at(lines, &1 - 1, "") =~ pattern)),
      do: nil,
      else: "no @spec for #{function} on its line (generated by a macro?)"
  end

  @input_module "ElixirTypeMigrator.Input"
  @names_key {__MODULE__, :names}
  @max_new_names 256
  @placeholder ~r/_?[Ee]tm(\d+)q/

  @doc """
  Translates the `@spec`s of one function given as source text, e.g.
  `"@spec f(integer) :: :ok"`. The text may also define the `@type`s it uses.

  Returns the `@assert_type_form` and the type references the input does not
  define; those become gradual `dynamic()` in arguments and their upper bound
  in returns. The text is only parsed, never evaluated.

  Safe for untrusted input: names the VM does not already know are parsed as
  placeholders from a fixed pool (see `@max_new_names`) and restored in the
  output, so the input does not grow the atom table, which is never collected.
  """
  @spec translate_spec(String.t()) ::
          {:ok, %{translation: String.t(), unresolved: [String.t()]}} | {:error, String.t()}
  def translate_spec(text) when is_binary(text) do
    Process.put(@names_key, %{})

    result =
      with {:ok, body} <- parse_input(text),
           ast =
             {:defmodule, [line: 1],
              [{:__aliases__, [line: 1], [:ElixirTypeMigrator, :Input]}, [do: body]]},
           {:ok, form} <- single_form(ast) do
        {:ok, %{translation: "@assert_type_form " <> form, unresolved: unresolved(body)}}
      end

    restore(result, Process.delete(@names_key))
  end

  defp parse_input(text) do
    opts = [columns: false, existing_atoms_only: true, static_atoms_encoder: &encode_atom/2]

    case Code.string_to_quoted(text, opts) do
      {:ok, ast} ->
        {:ok, ast}

      {:error, {_meta, message, token}} ->
        {:error, "syntax error: #{format_error(message)}#{token}"}
    end
  end

  defp format_error({prefix, suffix}), do: "#{prefix}#{suffix}"
  defp format_error(message), do: to_string(message)

  ## Placeholder names
  #
  # Each name the VM does not know becomes `etm<i>q` (`Etm<i>q` for aliases,
  # `_etm<i>q` for underscored names), i < @max_new_names, so the input can
  # create at most 3 * @max_new_names atoms in total. The translator derives a
  # few atoms from names (struct names, renamed guard variables); the service
  # also refuses requests when the atom table is nearly full.

  defp encode_atom(token, _meta) do
    names = Process.get(@names_key, %{})

    case existing_atom(token) do
      {:ok, atom} ->
        {:ok, atom}

      :error ->
        case names do
          %{^token => {atom, _i}} ->
            {:ok, atom}

          _ when map_size(names) >= @max_new_names ->
            {:error, "too many distinct names (at most #{@max_new_names}): "}

          _ ->
            i = map_size(names)
            atom = placeholder(token, i)
            Process.put(@names_key, Map.put(names, token, {atom, i}))
            {:ok, atom}
        end
    end
  end

  # A token that looks like a placeholder always gets its own placeholder, so
  # restoring never confuses it with another name.
  defp existing_atom(token) do
    if Regex.match?(@placeholder, token),
      do: :error,
      else: {:ok, String.to_existing_atom(token)}
  rescue
    ArgumentError -> :error
  end

  defp placeholder(token, i) do
    case token do
      <<c, _::binary>> when c in ?A..?Z -> :"Etm#{i}q"
      "_" <> _ -> :"_etm#{i}q"
      _ -> :"etm#{i}q"
    end
  end

  defp restore(result, names) when names == %{}, do: result

  defp restore(result, names) do
    by_index = Map.new(names, fn {token, {_atom, i}} -> {Integer.to_string(i), token} end)

    fix = fn string ->
      Regex.replace(@placeholder, string, fn match, i ->
        case by_index do
          %{^i => token} ->
            if Regex.match?(~r/^[\w?!]+$/u, token), do: token, else: inspect(token)

          _ ->
            match
        end
      end)
    end

    case result do
      {:ok, %{translation: t, unresolved: u}} ->
        {:ok, %{translation: fix.(t), unresolved: Enum.map(u, fix)}}

      {:error, message} ->
        {:error, fix.(message)}
    end
  end

  defp single_form(ast) do
    types = TypeTranslator.process([ast])
    specs = SpecTranslator.process(ast)

    case Emitter.process(:descrize_assert, specs, types) do
      [{_lines, {@input_module, _fun}, form, _counts}] -> {:ok, form}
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
