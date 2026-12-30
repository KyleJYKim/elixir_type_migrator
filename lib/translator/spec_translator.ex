defmodule ElixirTypeMigrator.Translator.SpecTranslator do
  @moduledoc """
  Translates the `@spec`s in a module AST into Elixir Types. Does no I/O.

  1. Extract the specs (and the aliases in scope)
  2. Mark guard type variables
  3. Parse each TypeSpec
  4. Translate it to an Elixir Type

  Example:
      {:ok, ast} = ElixirTypeMigrator.Source.read("lib/foo.ex")
      SpecTranslator.process(ast)
  """

  import ElixirTypeMigrator.Translator.Utils

  def process(ast) do
    ast
    |> extract_spec
    |> mark_type_variable
    |> parse_spec
    |> translate_spec
  end

  defp extract_spec(ast) do
    # Note: Patterns are matched only when tried with elixir codes written on files (not from prompt).
    extractor = fn {ast, alias_acc, module_name_acc, spec_acc}, extractor_fun ->
      extractor_fun = &extractor_fun.(&1, extractor_fun)

      case ast do
        {def_kind, _, [{:__aliases__, _, module_name}, [do: module_ast]]}
        when def_kind in [:defmodule, :defprotocol] ->
          # `defmodule __MODULE__.Sub` — __MODULE__ is the (unresolved at AST level)
          # enclosing module; map it to the accumulated name. When it leads the alias
          # the name is already absolute and must not be prefixed again.
          leads_with_module? = match?([{:__MODULE__, _, _} | _], module_name)

          module_name_new =
            module_name
            |> Enum.reduce("", fn name, acc ->
              segment =
                case name do
                  {:__MODULE__, _, _} -> module_name_acc
                  _ -> Atom.to_string(name)
                end

              if acc == "", do: segment, else: acc <> "." <> segment
            end)

          module_name_acc =
            cond do
              leads_with_module? -> module_name_new
              module_name_acc == "" -> module_name_new
              true -> module_name_acc <> "." <> module_name_new
            end

          {module_ast, alias_acc, module_name_acc, spec_acc} |> extractor_fun.()

        {:__block__, _, block} ->
          block
          |> Enum.reduce({alias_acc, spec_acc}, fn block_ast, {alias_acc, spec_acc} ->
            {block_ast, alias_acc, module_name_acc, spec_acc} |> extractor_fun.()
          end)

        # Compile-time conditional definitions: @spec/def may live inside
        # cond/case/if/unless branches at module level. Descend into each branch.
        {control, _, _} when control in [:cond, :case, :if, :unless] ->
          ast
          |> branch_bodies()
          |> Enum.reduce({alias_acc, spec_acc}, fn body, {alias_acc, spec_acc} ->
            {body, alias_acc, module_name_acc, spec_acc} |> extractor_fun.()
          end)

        {:alias, _, [{{:., _, alias_module_paths}, _, alias_modules}]} ->
          alias_module_path =
            case alias_module_paths do
              [{:__MODULE__, _, nil}, :{}] ->
                module_name_acc

              [{:__aliases__, _, alias_module_paths}, :{}] ->
                alias_module_paths
                |> Enum.reduce("", fn name, acc ->
                  if acc == "", do: Atom.to_string(name), else: acc <> "." <> Atom.to_string(name)
                end)
            end

          alias_modules_new =
            alias_modules
            |> Enum.map(fn {:__aliases__, _, modules} ->
              alias_module = modules |> Enum.reverse() |> hd

              end_module =
                modules
                |> Enum.reduce("", fn name, acc ->
                  if acc == "", do: Atom.to_string(name), else: acc <> "." <> Atom.to_string(name)
                end)

              {alias_module, alias_module_path <> "." <> end_module}
            end)

          {alias_acc ++ alias_modules_new, spec_acc}

        # alias __MODULE__, as: X  → X refers to the current module itself
        {:alias, _, [{:__MODULE__, _, nil}, [as: {:__aliases__, _, [aliased_name]}]]} ->
          {alias_acc ++ [{Atom.to_string(aliased_name), module_name_acc}], spec_acc}

        {:alias, _, [{:__aliases__, _, alias_modules}, [as: {:__aliases__, _, [aliased_name]}]]} ->
          alias_module_new =
            case alias_modules do
              [{:__MODULE__, _, nil} | alias_modules] ->
                alias_modules
                |> Enum.reduce(module_name_acc, fn name, acc ->
                  acc <> "." <> Atom.to_string(name)
                end)

              _ ->
                alias_modules
                |> Enum.reduce("", fn name, acc ->
                  if acc == "", do: Atom.to_string(name), else: acc <> "." <> Atom.to_string(name)
                end)
            end

          {alias_acc ++ [{Atom.to_string(aliased_name), alias_module_new}], spec_acc}

        {:alias, _, [{:__aliases__, _, alias_modules}]} ->
          alias_module_new =
            case alias_modules do
              [{:__MODULE__, _, nil} | alias_modules] ->
                alias_modules
                |> Enum.reduce(module_name_acc, fn name, acc ->
                  acc <> "." <> Atom.to_string(name)
                end)

              _ ->
                alias_modules
                |> Enum.reduce("", fn name, acc ->
                  if acc == "", do: Atom.to_string(name), else: acc <> "." <> Atom.to_string(name)
                end)
            end

          {alias_acc ++
             [{Atom.to_string(alias_modules |> Enum.reverse() |> hd), alias_module_new}],
           spec_acc}

        {:@, [line: line_num], [{:spec, _, [{:"::", _, [{fun_name, _, inputs}, output]}]}]} ->
          inputs = if inputs == nil, do: [], else: inputs

          {alias_acc,
           spec_acc ++ [{line_num, {"#{module_name_acc}", "#{fun_name}"}, inputs, output, nil}]}

        {:@, [line: line_num],
         [{:spec, _, [{:when, _, [{:"::", _, [{fun_name, _, inputs}, output]}, guards]}]}]} ->
          inputs = if inputs == nil, do: [], else: inputs

          {alias_acc,
           spec_acc ++ [{line_num, {"#{module_name_acc}", "#{fun_name}"}, inputs, output, guards}]}

        _ ->
          {alias_acc, spec_acc}
      end
    end

    {ast, [], "", []} |> extractor.(extractor)
  end

  defp mark_type_variable({alias_info, spec_tree}) do
    type_var_marker = fn {line_num, name, inputs, output, guards} ->
      inputs =
        inputs
        |> Enum.map(fn input ->
          Macro.prewalk(input, fn type ->
            if guards == nil,
              do: type,
              else:
                guards
                |> Enum.reduce(type, fn {k, _v}, acc ->
                  case type do
                    {var_name, _, nil} ->
                      if var_name == k, do: {var_name, [], :__guard_type_variable__}, else: acc

                    _ ->
                      acc
                  end
                end)
          end)
        end)

      output =
        Macro.prewalk(output, fn type ->
          if guards == nil,
            do: type,
            else:
              guards
              |> Enum.reduce(type, fn {k, _v}, acc ->
                case type do
                  {var_name, _, nil} ->
                    if var_name == k, do: {var_name, [], :__guard_type_variable__}, else: acc

                  _ ->
                    acc
                end
              end)
        end)

      # Constraints may refer to one another (`when f: (acc -> ret), ret: {:cont, acc}`),
      # so names are marked inside constraint definitions too.
      guards =
        if guards == nil,
          do: nil,
          else:
            guards
            |> Enum.map(fn {k, v} ->
              {k,
               Macro.prewalk(v, fn
                 {var_name, _, nil} = type ->
                   if Keyword.has_key?(guards, var_name),
                     do: {var_name, [], :__guard_type_variable__},
                     else: type

                 type ->
                   type
               end)}
            end)

      {line_num, name, inputs, output, guards}
    end

    {alias_info, spec_tree |> Enum.map(type_var_marker)}
  end

  defp parse_spec({alias_info, spec_tree}) do
    total_parser = fn {line_num, {module_name, fun_name}, inputs, output, guards} ->
      inputs = inputs |> Enum.map(fn type -> type |> parse(module_name) end)
      output = output |> parse(module_name)

      guards =
        if guards == nil,
          do: nil,
          else: guards |> Enum.map(fn {k, v} -> {k, v |> parse(module_name)} end)

      {line_num, {module_name, fun_name}, inputs, output, guards}
    end

    {alias_info, spec_tree |> Enum.map(total_parser)}
  end

  defp translate_spec({alias_info, parsed_spec_tree}) do
    total_translator = fn {line_num, name, inputs, output, guards} ->
      translation = &translate(&1, guards)
      inputs = inputs |> Enum.map(fn input -> input |> translation.() end)
      output = output |> translation.()

      guards =
        if guards == nil,
          do: nil,
          else: guards |> Enum.map(fn {var, type} -> {var, type |> translation.()} end)

      # Inputs and output keep their constraint names (the `when` rendering shows them);
      # only the definitions are resolved, so each one is free of other constraints.
      guards =
        if guards == nil,
          do: nil,
          else:
            Enum.map(guards, fn {var, type} ->
              {var, resolve_constraints(type, guards, [var])}
            end)

      {line_num, name, inputs, output, guards}
    end

    {alias_info, parsed_spec_tree |> Enum.map(total_translator)}
  end

  # Substitutes `when` constraints transitively, through tuples and lists alike.
  # A constraint that reaches itself (`when a: [a]`) is recursion and stays dynamic().
  defp resolve_constraints({:guard_type_var, var} = type, guards, visited) do
    cond do
      var in visited -> :dynamic
      Keyword.has_key?(guards, var) -> resolve_constraints(guards[var], guards, [var | visited])
      true -> type
    end
  end

  defp resolve_constraints(list, guards, visited) when is_list(list),
    do: Enum.map(list, &resolve_constraints(&1, guards, visited))

  defp resolve_constraints(tuple, guards, visited) when is_tuple(tuple) do
    tuple
    |> Tuple.to_list()
    |> Enum.map(&resolve_constraints(&1, guards, visited))
    |> List.to_tuple()
  end

  defp resolve_constraints(other, _guards, _visited), do: other
end
