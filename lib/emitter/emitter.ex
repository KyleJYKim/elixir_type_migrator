defmodule ElixirTypeMigrator.Emitter do
  alias Module.Types.Descr
  alias ElixirTypeMigrator.Translator.Approximator, as: Approx
  import ElixirTypeMigrator.TypeTable
  import ElixirTypeMigrator.Translator.Utils

  @std_rmt_type_table :std_rmt_types

  def process(:stringify_direct, {_alias_info, translated_specs})
      when is_list(translated_specs) do
    translated_specs
    # |> Enum.map(fn x -> x |> IO.inspect(label: "\n ### GROUPBY SPEC FUNCTION RESULT \n") end)
    |> group_by_notation
    # |> Enum.map(fn x -> x |> IO.inspect(label: "\n ### RENAME SPEC FUNCTION RESULT \n") end)
    |> rename_type_variables
    # |> Enum.map(fn x -> x |> IO.inspect(label: "\n ### STRINGIFY ELIXIR TYPE FUNCTION RESULT \n") end)
    |> stringify_elixir_types
  end

  def process(:stringify_replace, {alias_info, translated_specs}, user_types)
      when is_list(alias_info) and is_list(translated_specs) and is_map(user_types) do
    translated_specs
    |> replace_user_types(alias_info, user_types)
    # |> Enum.map(fn x -> x |> IO.inspect(label: "\n ### GROUPBY SPEC FUNCTION RESULT \n") end)
    |> group_by_notation
    # |> Enum.map(fn x -> x |> IO.inspect(label: "\n ### RENAME SPEC FUNCTION RESULT \n") end)
    |> rename_type_variables
    # |> Enum.map(fn x -> x |> IO.inspect(label: "\n ### STRINGIFY ELIXIR TYPE FUNCTION RESULT \n") end)
    |> stringify_elixir_types
  end

  def process(:descrize_annotation, {alias_info, translated_specs}, user_types)
      when is_list(alias_info) and is_list(translated_specs) and is_map(user_types) do
    translated_specs
    |> replace_user_types(alias_info, user_types)
    # |> Enum.map(fn x -> x |> IO.inspect(label: "\n ### GROUPBY SPEC FUNCTION RESULT \n") end)
    |> group_by_notation
    # |> Enum.map(fn x -> x |> IO.inspect(label: "\n ### RENAME SPEC FUNCTION RESULT \n") end)
    |> replace_type_variables
    # |> Enum.map(fn x -> x |> IO.inspect(label: "\n ### DESCRIZE ELIXIR TYPE FUNCTION RESULT \n") end)
    |> descrize_elixir_types
  end

  def process(:descrize_assert, {alias_info, translated_specs}, user_types)
      when is_list(alias_info) and is_list(translated_specs) and is_map(user_types) do
    translated_specs
    |> replace_user_types(alias_info, user_types)
    # |> Enum.map(fn x -> x |> IO.inspect(label: "\n ### GROUPBY SPEC FUNCTION RESULT \n") end)
    |> group_by_notation
    # |> Enum.map(fn x -> x |> IO.inspect(label: "\n ### RENAME SPEC FUNCTION RESULT \n") end)
    |> replace_type_variables
    # |> Enum.map(fn x -> x |> IO.inspect(label: "\n ### DESCRIZE ELIXIR TYPE FUNCTION RESULT \n") end)
    |> descrize_elixir_types_in_string
  end

  # The gradual leaves themselves, per contract, for reporting what stayed
  # unresolved: [{lines, {module, function}, [leaf]}]. Same pipeline as
  # :descrize_assert, so the leaves are exactly the ones it counts.
  def process(:gradual_leaves, {alias_info, translated_specs}, user_types)
      when is_list(alias_info) and is_list(translated_specs) and is_map(user_types) do
    translated_specs
    |> replace_user_types(alias_info, user_types)
    |> group_by_notation
    |> replace_type_variables
    |> Enum.map(fn [{_, name, _, _} | _] = group ->
      lines = Enum.map(group, fn {line, _, _, _} -> line end)
      {lines, name, Enum.flat_map(group, fn {_, _, ins, out} -> gradual_leaves([out | ins]) end)}
    end)
  end

  defp replace_user_types(translated_spec_list, alias_info, user_type_map) do
    replacing = fn {type, current_module_name}, replacing_fun ->
      replacing_fun = &replacing_fun.({&1, current_module_name}, replacing_fun)

      case type do
        {:union, {type_left, type_right}} ->
          {:union, {type_left |> replacing_fun.(), type_right |> replacing_fun.()}}

        {:fun, {:all_arity, type_out}} ->
          {:fun, {:all_arity, type_out |> replacing_fun.()}}

        {:fun, {types_in, type_out}} ->
          {:fun,
           {types_in |> Enum.map(fn type -> type |> replacing_fun.() end),
            type_out |> replacing_fun.()}}

        {:non_empty_list, {type_content, type_termination}} ->
          {:non_empty_list,
           {type_content |> replacing_fun.(), type_termination |> replacing_fun.()}}

        {:tuple, types} ->
          {:tuple, types |> Enum.map(fn type -> type |> replacing_fun.() end)}

        {:struct, {strt_name, fields}} ->
          new_fields =
            fields
            |> Enum.map(fn {type_left, type_right} ->
              {type_left |> replacing_fun.(), type_right |> replacing_fun.()}
            end)
            |> normalize_map_fields(fields)

          {:struct, {strt_name, new_fields}}

        {:closed_map, fields} ->
          new_fields =
            fields
            |> Enum.map(fn {type_left, type_right} ->
              {type_left |> replacing_fun.(), type_right |> replacing_fun.()}
            end)
            |> normalize_map_fields(fields)

          {:closed_map, new_fields}

        {:if_set, type} ->
          {:if_set, type |> replacing_fun.()}

        {:dynamic, type} ->
          {:dynamic, type |> replacing_fun.()}

        # {:interval, {digit1, digit2}} -> "#{digit1}..#{digit2}"
        # {:atom, nil} -> "nil"
        # {:atom, true} -> "true"
        # {:atom, false} -> "false"
        # {:atom, atom} -> ":" <> "#{atom}"
        # {:guard_var, type_var} -> "#{type_var}"
        # :... -> "..."
        {:remote_type, {{modules, user_type}, elements}} when is_list(elements) ->
          # Resolve the arguments in the caller's context before the search substitutes
          # them into the (callee) definition; otherwise a caller-local type passed as an
          # argument stays unresolved and renders as dynamic(). Built-in types (term(),
          # integer(), ...) also parse as {:user_type, name} but have no definition to
          # find, so leave anything that does not resolve raw for the renderer.
          elements =
            Enum.map(elements, fn el ->
              case el |> replacing_fun.() do
                {:def_not_found, _} -> el
                resolved -> resolved
              end
            end)

          module_full =
            modules
            |> Enum.reduce("", fn module, acc ->
              module = Atom.to_string(module)
              if acc == "", do: module, else: acc <> "." <> module
            end)

          case {:__search__, user_type, elements, current_module_name <> "." <> module_full}
               |> replacing_fun.() do
            :__not_found__ ->
              case {:__search__, user_type, elements, module_full} |> replacing_fun.() do
                :__not_found__ ->
                  alias_module_full = resolve_alias(alias_info, module_full)

                  if alias_module_full != nil do
                    case {:__search__, user_type, elements, alias_module_full}
                         |> replacing_fun.() do
                      :__not_found__ -> {:def_not_found, {modules, user_type}}
                      definition -> definition
                    end
                  else
                    {:def_not_found, {modules, user_type}}
                  end

                definition ->
                  definition
              end

            definition ->
              definition
          end

        {:remote_type, {modules, user_type}} ->
          module_full =
            modules
            |> Enum.reduce("", fn x, acc ->
              module = Atom.to_string(x)
              if acc == "", do: module, else: acc <> "." <> module
            end)

          # Search module: given module, current module + given module, and aliased module
          case {:__search__, user_type, current_module_name <> "." <> module_full}
               |> replacing_fun.() do
            :__not_found__ ->
              case {:__search__, user_type, module_full} |> replacing_fun.() do
                :__not_found__ ->
                  alias_module_full = resolve_alias(alias_info, module_full)

                  if alias_module_full != nil do
                    case {:__search__, user_type, alias_module_full} |> replacing_fun.() do
                      :__not_found__ -> {:def_not_found, {modules, user_type}}
                      definition -> definition
                    end
                  else
                    {:def_not_found, {modules, user_type}}
                  end

                definition ->
                  definition
              end

            definition ->
              definition
          end

        {:user_type, {user_type, elements}} when is_list(elements) ->
          # See the remote clause above: resolve caller-context arguments, but leave
          # built-ins / unresolvables raw for the renderer.
          elements =
            Enum.map(elements, fn el ->
              case el |> replacing_fun.() do
                {:def_not_found, _} -> el
                resolved -> resolved
              end
            end)

          case {:__search__, user_type, elements, current_module_name} |> replacing_fun.() do
            :__not_found__ -> {:def_not_found, {user_type, elements}}
            definition -> definition
          end

        {:user_type, user_type} ->
          case {:__search__, user_type, current_module_name} |> replacing_fun.() do
            :__not_found__ -> {:def_not_found, user_type}
            definition -> definition
          end

        {:__search__, user_type, elements, module_name} ->
          result =
            case Map.fetch(user_type_map, module_name) do
              :error -> lookup_type(@std_rmt_type_table, module_name)
              fetched_val -> fetched_val
            end

          case result do
            {:ok, defined_types} ->
              defined_types
              |> Enum.find_value(:__not_found__, fn {defined_type_from_map, definition} ->
                case defined_type_from_map do
                  {:user_type, {user_type_from_map, elements_from_map}} ->
                    if user_type_from_map == user_type and
                         length(elements) == length(elements_from_map) do
                      Enum.zip(elements_from_map, elements)
                      |> replace_user_type_variables(definition)
                    end

                  _ ->
                    nil
                end
              end)

            :error ->
              :__not_found__
          end

        {:__search__, user_type, module_name} ->
          # Enum.map(user_type_map, fn {k, v} -> if k == "Cachex.Spec", do: IO.inspect(v), else: IO.inspect(k) end)
          # IO.inspect(user_type_map)
          # module_name |> IO.inspect()
          result =
            case Map.fetch(user_type_map, module_name) do
              :error -> lookup_type(@std_rmt_type_table, module_name)
              fetched_val -> fetched_val
            end

          case result do
            {:ok, defined_types} ->
              defined_types
              |> Enum.find_value(:__not_found__, fn {{:user_type, user_type_from_map}, definition} ->
                if user_type_from_map == user_type, do: definition
              end)

            :error ->
              :__not_found__
          end

        _ ->
          type
      end
    end

    translated_spec_list
    |> Enum.map(fn {line_num, {module_name, fun_name}, inputs, output, guards} ->
      inputs = inputs |> Enum.map(fn input -> {input, module_name} |> replacing.(replacing) end)
      output = {output, module_name} |> replacing.(replacing)

      guards =
        if guards == nil,
          do: nil,
          else:
            guards |> Enum.map(fn {k, v} -> {k, {v, module_name} |> replacing.(replacing)} end)

      {line_num, {module_name, fun_name}, inputs, output, guards}
    end)
  end

  # Resolve a (possibly multi-segment) module name through the aliases captured
  # for the file. Handles both an exact alias (`alias Foo.Bar` → "Bar") and a
  # prefix alias where a child is referenced (`alias Foo.Bar` + `Bar.Baz.t()`
  # → "Foo.Bar.Baz").
  defp resolve_alias(alias_info, module_full) do
    Enum.find_value(alias_info, nil, fn {aliased_name, alias_module} ->
      # aliased_name may be an atom (from multi-aliases like `alias Foo.{A, B}`)
      # or a string (from `alias Foo.Bar`); normalize before comparing.
      name = to_string(aliased_name)
      target = to_string(alias_module)

      cond do
        name == module_full ->
          target

        String.starts_with?(module_full, name <> ".") ->
          target <> "." <> String.replace_prefix(module_full, name <> ".", "")

        true ->
          nil
      end
    end)
  end

  # Re-normalize struct/closed_map fields after user-type replacement, mirroring
  # the field handling in ElixirTypeMigrator.Translator.Utils (closed_map translation):
  #   * a field's optionality is carried by an `:if_set` wrapper on its value
  #   * atom keys are tagged :atom_req / :atom_opt so Approx.map re-derives if_set
  #   * key unions expand into separate fields; value unions flatten into a list
  # Approx.promote/Approx.map then merge same-key fields and re-apply if_set.
  defp normalize_map_fields(replaced_fields, org_fields) do
    flatten = fn type, flatten_fun ->
      flatten_fun = &flatten_fun.(&1, flatten_fun)

      case type do
        {:union, {type_l, type_r}} -> flatten_fun.(type_l) ++ flatten_fun.(type_r)
        _ -> [type]
      end
    end

    replaced_fields
    |> Enum.zip(org_fields)
    |> Enum.flat_map(fn {{new_left, new_right}, {org_left, _org_right}} ->
      # optionality is decided by the key (left) type, i.e., singleton atom,
      # and then here it also checks if a singleton is replaced or flattened before.
      optional? =
        case new_left do
          {:atom, _singleton} ->
            if new_left != org_left do
              false
            else
              case new_right do
                {:if_set, _type_r} -> true
                _ -> false
              end
            end

          _ ->
            true
        end

      # strip the :if_set to be evaluated in Approx module
      new_right =
        case new_right do
          {:if_set, type_r} -> type_r
          _ -> new_right
        end
        |> flatten.(flatten)

      new_left
      |> flatten.(flatten)
      |> Enum.map(fn key ->
        tagged_key =
          case key do
            {:atom, singleton} ->
              if optional?, do: {:atom_opt, singleton}, else: {:atom_req, singleton}

            _ ->
              key
          end

        {tagged_key, new_right}
      end)
    end)
    |> Approx.promote()
    |> Approx.map()
  end

  defp replace_user_type_variables(elements_zipped, definition) do
    # [{{:user_type_var, :data}, _definition}]
    elements_zipped
    |> Enum.reduce(definition, fn {{:user_type_var, user_type_var}, defined_type}, acc ->
      search_type_var = fn type_node, search_fun ->
        search_fun = &search_fun.(&1, search_fun)

        case type_node do
          {:union, {type_left, type_right}} ->
            {:union, {type_left |> search_fun.(), type_right |> search_fun.()}}

          {:fun, {:all_arity, type_out}} ->
            {:fun, {:all_arity, type_out |> search_fun.()}}

          {:fun, {types_in, type_out}} ->
            {:fun,
             {types_in |> Enum.map(fn type -> type |> search_fun.() end),
              type_out |> search_fun.()}}

          {:non_empty_list, {type_content, type_termination}} ->
            {:non_empty_list, {type_content |> search_fun.(), type_termination |> search_fun.()}}

          {:tuple, types} ->
            {:tuple, types |> Enum.map(fn type -> type |> search_fun.() end)}

          {:struct, {strt_name, fields}} ->
            {:struct,
             {strt_name,
              fields
              |> Enum.reduce([], fn {type_left, type_right}, acc ->
                expanding_union = fn {type_l, type_r}, expanding_fun ->
                  case type_l do
                    {:union, {union_l, union_r}} ->
                      [{union_l, type_r}] ++ expanding_fun.({union_r, type_r}, expanding_fun)

                    _ ->
                      [{type_l, type_r}]
                  end
                end

                acc ++
                  expanding_union.(
                    {type_left |> search_fun.(), type_right |> search_fun.()},
                    expanding_union
                  )
              end)}}

          {:closed_map, fields} ->
            {:closed_map,
             fields
             |> Enum.reduce([], fn {type_left, type_right}, acc ->
               expanding_union = fn {type_l, type_r}, expanding_fun ->
                 case type_l do
                   {:union, {union_l, union_r}} ->
                     [{union_l, type_r}] ++ expanding_fun.({union_r, type_r}, expanding_fun)

                   _ ->
                     [{type_l, type_r}]
                 end
               end

               acc ++
                 expanding_union.(
                   {type_left |> search_fun.(), type_right |> search_fun.()},
                   expanding_union
                 )
             end)}

          {:if_set, type} ->
            {:if_set, type |> search_fun.()}

          {:dynamic, type} ->
            {:dynamic, type |> search_fun.()}

          {:user_type_var, type} ->
            if type == user_type_var, do: defined_type, else: type_node

          _ ->
            type_node
        end
      end

      acc |> search_type_var.(search_type_var)
    end)
  end

  defp group_by_notation(translated_spec_list) do
    translated_spec_list
    |> Enum.reduce([], fn spec_info, acc ->
      {_, name, inputs, _, _} = spec_info

      {prev_name, prev_arity} =
        case acc do
          [] ->
            {"", nil}

          [head | _] ->
            {_, prev_name, prev_inputs, _, _} = hd(head)
            {prev_name, length(prev_inputs)}
        end

      if prev_name == name and prev_arity == length(inputs) do
        [head | tail] = acc
        [head ++ [spec_info]] ++ tail
      else
        [[spec_info]] ++ acc
      end
    end)
    |> Enum.reverse()
  end

  defp rename_type_variables(grouped_translated_spec_list) do
    grouped_translated_spec_list
    |> Enum.map(fn group ->
      if length(group) == 1 do
        group
      else
        group
        |> Enum.reduce({[], %{}}, fn {line_num, name, inputs, output, guards},
                                     {acc_notation, found_names} ->
          if guards == nil do
            {acc_notation ++ [{line_num, name, inputs, output, guards}], found_names}
          else
            {new_guards, new_found_names} =
              guards
              |> Enum.reduce({[], found_names}, fn {name, type}, {acc_guards, acc_found_guards} ->
                {renamed_guard, new_found_names} =
                  acc_found_guards
                  |> Map.get_and_update(name, fn t_lst ->
                    if t_lst == nil do
                      {{name, type}, [{type, 1}]}
                    else
                      new_num = length(t_lst) + 1

                      if t_lst |> Enum.unzip() |> elem(0) |> Enum.member?(type) do
                        {:duplicate, t_lst}
                      else
                        {{String.to_atom("#{name}_#{new_num}"), type}, t_lst ++ [{type, new_num}]}
                      end
                    end
                  end)

                if renamed_guard == :duplicate do
                  {acc_guards, new_found_names}
                else
                  {acc_guards ++ [renamed_guard], new_found_names}
                end
              end)

            renamer = fn type, renamer_fun ->
              renamer_fun = &renamer_fun.(&1, renamer_fun)

              case type do
                {:guard_type_var, var} ->
                  type = guards[var]

                  idx =
                    new_found_names[var]
                    |> Enum.unzip()
                    |> elem(0)
                    |> Enum.find_index(fn t -> t == type end)

                  num = new_found_names[var] |> Enum.unzip() |> elem(1) |> Enum.at(idx)

                  if num == 1 or num == nil,
                    do: {:guard_type_var, var},
                    else: {:guard_type_var, String.to_atom("#{var}_#{num}")}

                {type1, type2} ->
                  {type1 |> renamer_fun.(), type2 |> renamer_fun.()}

                _ ->
                  type
              end
            end

            new_inputs = inputs |> Enum.map(&renamer.(&1, renamer))
            new_output = output |> renamer.(renamer)

            {acc_notation ++ [{line_num, name, new_inputs, new_output, new_guards}],
             new_found_names}
          end
        end)
        |> elem(0)
      end
    end)
  end

  defp stringify_elixir_types(renamed_grouped_translated_spec_list) do
    placing = fn type, placing_fun ->
      placing_fun = &placing_fun.(&1, placing_fun)

      case type do
        {:union, {type_left, type_right}} ->
          "#{type_left |> placing_fun.()} or #{type_right |> placing_fun.()}"

        {:fun, {:all_arity, type_out}} ->
          "(" <>
            "( -> #{type_out |> placing_fun.()}) or ... or (none(), ..., none() -> #{type_out |> placing_fun.()})" <>
            ")"

        # 0..255 |> Stream.map(&({:fun, {List.duplicate(:none, &1), type_out}})) |> Enum.reverse()
        #        |> Enum.reduce(nil, fn t, acc -> if acc == nil, do: t, else: {:union, {t, acc}} end) |> placing_fun.()
        {:fun, {types_in, type_out}} ->
          "(" <>
            "#{types_in |> Enum.reduce(" ", fn t, acc -> if acc == " ", do: t |> placing_fun.(), else: acc <> ", " <> (t |> placing_fun.()) end)} -> #{type_out |> placing_fun.()}" <>
            ")"

        {:non_empty_list, {type_content, type_termination}} ->
          "non_empty_list(" <>
            "#{type_content |> placing_fun.()}, #{type_termination |> placing_fun.()}" <> ")"

        {:tuple, types} ->
          types_str =
            types
            |> Enum.reduce("", fn type, acc ->
              type_str = "#{type |> placing_fun.()}"
              if acc == "", do: type_str, else: acc <> ", " <> type_str
            end)

          "{" <> types_str <> "}"

        {:struct, {strt_name, fields}} ->
          fields_str =
            fields
            |> Enum.reduce("", fn {type_left, type_right}, acc ->
              field_str =
                "#{type_left |> placing_fun.()}" <> " => " <> "#{type_right |> placing_fun.()}"

              if acc == "", do: field_str, else: acc <> ", " <> field_str
            end)

          "%#{strt_name}{" <> fields_str <> "}"

        # the one and only open map from TypeSpecs
        {:closed_map, [{:term, {:if_set, :term}}]} ->
          "%{...}"

        {:closed_map, fields} ->
          fields_str =
            fields
            |> Enum.reduce("", fn {type_left, type_right}, acc ->
              field_str =
                if {type_left, type_right} == {:term, {:if_set, :term}} do
                  "..."
                else
                  "#{type_left |> placing_fun.()}" <> " => " <> "#{type_right |> placing_fun.()}"
                end

              if acc == "", do: field_str, else: acc <> ", " <> field_str
            end)

          "%{" <> fields_str <> "}"

        :... ->
          "..."

        {:if_set, type} ->
          "if_set(" <> "#{type |> placing_fun.()}" <> ")"

        {:interval, {digit1, digit2}} ->
          "#{digit1}..#{digit2}"

        {:atom, nil} ->
          "nil"

        {:atom, true} ->
          "true"

        {:atom, false} ->
          "false"

        {:atom, atom} ->
          ":" <> "#{atom}"

        {:guard_type_var, type_var} ->
          "#{type_var}"

        {:user_type_var, user_type_var} ->
          "#{user_type_var}"

        {{:user_type_var, user_type_var}, type} ->
          "#{user_type_var} :: #{type |> placing_fun.()}"

        {:remote_type, {{modules, user_type}, elements}} when is_list(elements) ->
          module_full =
            modules
            |> Enum.reduce("", fn module, acc ->
              module = Atom.to_string(module)
              if acc == "", do: module, else: acc <> "." <> module
            end)

          element_full =
            elements
            |> Enum.reduce("", fn elem, acc ->
              elem = elem |> placing_fun.()
              if acc == "", do: elem, else: acc <> ", " <> elem
            end)

          "#{module_full}.#{user_type |> placing_fun.()}(#{element_full})"

        {:remote_type, {modules, user_type}} ->
          module_full =
            modules
            |> Enum.reduce("", fn x, acc ->
              module = Atom.to_string(x)
              if acc == "", do: module, else: acc <> "." <> module
            end)

          "#{module_full}.#{user_type |> placing_fun.()}"

        {:user_type, {user_type, elements}} when is_list(elements) ->
          element_full =
            elements
            |> Enum.reduce("", fn elem, acc ->
              elem = elem |> placing_fun.()
              if acc == "", do: elem, else: acc <> ", " <> elem
            end)

          "#{user_type |> placing_fun.()}(#{element_full})"

        {:user_type, user_type} ->
          "#{user_type |> placing_fun.()}"

        {:dynamic, type} ->
          "dynamic(" <> "#{type |> placing_fun.()}" <> ")"

        :dynamic ->
          "dynamic()"

        {:def_not_found, _type} ->
          "dynamic()"

        _ ->
          if type in get_basic_types(), do: "#{type}()", else: "#{type}"
      end
    end

    renamed_grouped_translated_spec_list
    |> Enum.map(fn group ->
      {line_nums, name, body, guard} =
        group
        |> Enum.reduce({[], "", "", ""}, fn {line_num, name, inputs, output, guards},
                                            {acc_line_nums, _acc_name, acc_body, acc_guard} ->
          inputs_str =
            inputs
            |> Enum.reduce(" ", fn input, acc ->
              if acc == " ",
                do: input |> placing.(placing),
                else: acc <> ", " <> (input |> placing.(placing))
            end)

          output_str = output |> placing.(placing)
          str_body = inputs_str <> " -> " <> output_str

          str_guard =
            if guards == nil,
              do: "",
              else:
                "#{guards |> Enum.reduce("", fn {var, type}, acc -> if acc == "", do: "#{var}: #{type |> placing.(placing)}", else: acc <> ", " <> "#{var}: #{type |> placing.(placing)}" end)}"

          new_acc_line_num = acc_line_nums ++ [line_num]

          new_acc_body =
            if acc_body == "", do: str_body, else: "(" <> acc_body <> ") and (" <> str_body <> ")"

          new_acc_guard =
            if guards == nil,
              do: acc_guard,
              else: if(acc_guard == "", do: str_guard, else: acc_guard <> ", " <> str_guard)

          {new_acc_line_num, name, new_acc_body, new_acc_guard}
        end)

      full_expression = "$ " <> if guard == "", do: body, else: body <> " when " <> guard
      {line_nums, name, full_expression}
    end)
  end

  defp replace_type_variables(grouped_translated_spec_list) do
    grouped_translated_spec_list
    |> Enum.map(fn group ->
      group
      |> Enum.map(fn {line_num, name, inputs, output, guards} ->
        if guards == nil do
          {line_num, name, inputs, output}
        else
          replacer = fn type, replacer_fun ->
            replacer_fun = &replacer_fun.(&1, replacer_fun)

            case type do
              {:guard_type_var, var} -> guards[var]
              {type1, type2} -> {type1 |> replacer_fun.(), type2 |> replacer_fun.()}
              # tuple elements and function arguments are lists
              list when is_list(list) -> Enum.map(list, replacer_fun)
              _ -> type
            end
          end

          new_inputs = inputs |> Enum.map(&replacer.(&1, replacer))
          new_output = output |> replacer.(replacer)
          {line_num, name, new_inputs, new_output}
        end
      end)
    end)
  end

  defp descrize_elixir_types(renamed_grouped_translated_spec_list) do
    descrizing = fn type, descrizing_fun ->
      descrizing_fun = &descrizing_fun.(&1, descrizing_fun)

      case type do
        {:union, {type_left, type_right}} ->
          Descr.union(type_left |> descrizing_fun.(), type_right |> descrizing_fun.())

        {:fun, {:all_arity, type_out}} ->
          0..255
          |> Stream.map(&{:fun, {List.duplicate(:none, &1), type_out}})
          |> Enum.reverse()
          |> Enum.reduce(nil, fn t, acc -> if acc == nil, do: t, else: {:union, {t, acc}} end)
          |> descrizing_fun.()

        {:fun, {types_in, type_out}} ->
          Descr.fun(types_in |> Enum.map(descrizing_fun), type_out |> descrizing_fun.())

        {:non_empty_list, {type_content, type_termination}} ->
          Descr.non_empty_list(
            type_content |> descrizing_fun.(),
            type_termination |> descrizing_fun.()
          )

        {:tuple, types} ->
          Descr.tuple(types |> Enum.map(descrizing_fun))

        {:struct, {:__struct_top__, _fields}} ->
          Descr.closed_map([
            {:__struct__, Descr.atom()},
            {Descr.atom() |> Descr.to_domain_keys(), {:if_set, :term} |> descrizing_fun.()}
          ])

        {:struct, {strt_name, fields}} ->
          fields_descr =
            fields
            |> Enum.map(fn {{:atom, atom}, type_right} ->
              {atom, type_right |> descrizing_fun.()}
            end)

          Descr.closed_map([__struct__: Descr.atom([strt_name])] ++ fields_descr)

        # the one and only open map from TypeSpecs
        {:closed_map, [{:term, {:if_set, :term}}]} ->
          Descr.open_map()

        {:closed_map, fields} ->
          fields_descr =
            fields
            |> Enum.map(fn {type_left, type_right} ->
              case type_left do
                {:atom, atom} ->
                  {atom, type_right |> descrizing_fun.()}

                _ ->
                  {type_left |> descrizing_fun.() |> Descr.to_domain_keys(),
                   type_right |> descrizing_fun.()}
              end
            end)

          Descr.closed_map(fields_descr)

        :... ->
          "..."

        {:if_set, type} ->
          Descr.if_set(type |> descrizing_fun.())

        {:interval, {_digit1, _digit2}} ->
          Descr.dynamic(Descr.integer())

        {:atom, nil} ->
          Descr.atom([nil])

        {:atom, true} ->
          Descr.atom([true])

        {:atom, false} ->
          Descr.atom([false])

        {:atom, atom} ->
          Descr.atom([atom])

        # {:guard_type_var, type_var} -> NOT DEFINED IN DESCR

        :none ->
          Descr.none()

        :term ->
          Descr.term()

        :pid ->
          Descr.pid()

        :port ->
          Descr.port()

        :reference ->
          Descr.reference()

        :integer ->
          Descr.integer()

        :float ->
          Descr.float()

        :atom ->
          Descr.atom()

        :binary ->
          Descr.binary()

        :bitstring ->
          Descr.bitstring_no_binary()

        :empty_list ->
          Descr.empty_list()

        :tuple ->
          Descr.tuple()

        :open_map ->
          Descr.open_map()

        :fun ->
          Descr.fun()

        :list ->
          Descr.list(:term)

        # def empty_map(), do: %{map: @map_empty}
        # def list(type), do: list_descr(type, @empty_list, true)

        {:dynamic, type} ->
          Descr.dynamic(type |> descrizing_fun.())

        :dynamic ->
          Descr.dynamic()

        {:def_not_found, _type} ->
          Descr.dynamic()

        _ ->
          Descr.dynamic()
      end
    end

    renamed_grouped_translated_spec_list
    |> Enum.map(fn group ->
      group
      |> Enum.reduce({[], nil, nil}, fn {line_num, name, inputs, output},
                                        {acc_line_nums, _acc_name, acc_body} ->
        inputs_descr = inputs |> Enum.map(fn input -> input |> descrizing.(descrizing) end)
        output_descr = output |> descrizing.(descrizing)
        body_descr = Descr.fun(inputs_descr, output_descr)

        new_acc_line_num = acc_line_nums ++ [line_num]

        new_acc_body =
          if acc_body == nil, do: body_descr, else: Descr.intersection(acc_body, body_descr)

        {new_acc_line_num, name, new_acc_body}
      end)
    end)
  end

  # Renders each spec as an `@assert_type_form` string.
  #
  # Every type is rendered at a polarity: :neg for arguments, :pos for returns;
  # the arguments of a function type flip it. An unresolved type must make no
  # claim about its part of the contract. In arguments the gradual `dynamic()`
  # does that. In returns
  # it does not, because the fork checks asserted returns with strict subtyping,
  # under which no body type is a subtype of `dynamic()` (gldubc/elixir 3684a541).
  # So in returns an unresolved type becomes its upper bound: `term()`, and `t`
  # for `dynamic(t)`.
  defp descrize_elixir_types_in_string(renamed_grouped_translated_spec_list) do
    descrizing = fn type, pol, descrizing_fun ->
      raw_fun = descrizing_fun
      descrizing_fun = &raw_fun.(&1, pol, raw_fun)
      flipped_fun = &raw_fun.(&1, flip(pol), raw_fun)

      case type do
        {:union, {type_left, type_right}} ->
          type_l = type_left |> descrizing_fun.()
          type_r = type_right |> descrizing_fun.()
          "#{type_l} or #{type_r}"

        {:fun, {:all_arity, type_out}} ->
          0..255
          |> Stream.map(&{:fun, {List.duplicate(:none, &1), type_out}})
          |> Enum.reverse()
          |> Enum.reduce(nil, fn t, acc -> if acc == nil, do: t, else: {:union, {t, acc}} end)
          |> descrizing_fun.()

        {:fun, {types_in, type_out}} ->
          types_i =
            types_in
            |> Enum.reduce("", fn type_in, acc ->
              if acc == "",
                do: "#{type_in |> flipped_fun.()}",
                else: acc <> ", " <> "#{type_in |> flipped_fun.()}"
            end)

          type_o = type_out |> descrizing_fun.()
          "(#{types_i} -> #{type_o})"

        {:non_empty_list, {type_content, type_termination}} ->
          type_c = type_content |> descrizing_fun.()
          type_t = type_termination |> descrizing_fun.()
          "non_empty_list(#{type_c}, #{type_t})"

        {:tuple, types} ->
          types =
            types
            |> Enum.reduce("", fn type, acc ->
              if acc == "",
                do: "#{type |> descrizing_fun.()}",
                else: acc <> ", " <> "#{type |> descrizing_fun.()}"
            end)

          # "tuple([#{types}])"
          "{#{types}}"

        {:struct, {:__struct_top__, _fields}} ->
          fields = "atom() => if_set(term()), :__struct__ => atom()"
          "%{#{fields}}"

        {:struct, {strt_name, fields}} ->
          fields_descr =
            fields
            |> Enum.reduce("", fn {type_left, type_right}, acc ->
              if acc == "",
                do: "#{type_left |> descrizing_fun.()} => #{type_right |> descrizing_fun.()}",
                else:
                  acc <>
                    ", " <>
                    "#{type_left |> descrizing_fun.()} => #{type_right |> descrizing_fun.()}"

              # if acc == "", do: "{:#{atom}, #{type_right |> descrizing_fun.()}}", else: acc <> ", " <>  "{:#{atom}, #{type_right |> descrizing_fun.()}}"
            end)

          # A struct is always an Elixir module, whose runtime atom carries the
          # "Elixir." prefix (e.g. Plausible.Site is :"Elixir.Plausible.Site").
          # Emitting the bare :"Plausible.Site" yields a *different* atom, so a
          # `%Plausible.Site{}` pattern can never match it.
          strt_atom =
            case to_string(strt_name) do
              "Elixir." <> _ = full -> full
              name -> "Elixir." <> name
            end

          if fields == [] do
            # Struct fields unresolved (the defining module was not visited): the
            # exact closed struct type is unknown. A struct is a *closed* map, so
            # asserting an open map would mis-type it; instead mark it gradual
            # (consistent with how every other unresolvable definition is
            # widened to dynamic()), keeping the :__struct__ tag as the one
            # resolved fact.
            unknown = "%{atom() => if_set(term()), :__struct__ => :\"#{strt_atom}\"}"
            if pol == :pos, do: unknown, else: "dynamic(#{unknown})"
          else
            # All fields resolved: a struct is a closed map, emit it closed.
            "%{#{fields_descr}, :__struct__ => :\"#{strt_atom}\"}"
          end

        {:closed_map, fields} ->
          fields =
            fields
            |> Enum.reverse()
            |> Enum.reduce("", fn {type_left, type_right}, acc ->
              field = "#{type_left |> descrizing_fun.()} => #{type_right |> descrizing_fun.()}"
              if acc == "", do: field, else: acc <> ", " <> field
            end)

          "%{#{fields}}"

        :... ->
          "..."

        {:if_set, type} ->
          "if_set(#{type |> descrizing_fun.()})"

        # {:interval, {_digit1, _digit2}} -> "dynamic(integer())"
        {:interval, {_digit1, _digit2}} ->
          "integer()"

        # {:atom, nil} -> "atom([:nil])"
        # {:atom, true} -> "atom([:true])"
        # {:atom, false} -> "atom([:false])"
        # {:atom, atom} -> "atom([:#{atom}])"
        {:atom, nil} ->
          ":nil"

        {:atom, true} ->
          ":true"

        {:atom, false} ->
          ":false"

        {:atom, atom} ->
          # An atom may only be written bare when Elixir parses it back as the same
          # atom. Checking for " ", "-" and "." missed every other breaking char —
          # :HTTP/1 was emitted unquoted and read as :HTTP divided by 1, which the
          # type checker rejects with "literal 1 is not supported". Macro.classify_atom/1
          # is authoritative: :identifier (:ok) and :unquoted (:+, :Foo, :foo@bar)
          # round-trip bare. :quoted must be escaped, and :alias stays quoted because
          # its bare form (Plug.Conn) would read as a type reference, not an atom.
          case Macro.classify_atom(atom) do
            kind when kind in [:identifier, :unquoted] -> ":#{atom}"
            _ -> ":" <> inspect(Atom.to_string(atom))
          end

        # {:guard_type_var, type_var} -> NOT DEFINED IN DESCR

        :none ->
          "none()"

        :term ->
          "term()"

        :pid ->
          "pid()"

        :port ->
          "port()"

        :reference ->
          "reference()"

        :integer ->
          "integer()"

        :float ->
          "float()"

        :atom ->
          "atom()"

        :binary ->
          "binary()"

        :bitstring ->
          "bitstring_no_binary()"

        :empty_list ->
          "empty_list()"

        :tuple ->
          "tuple()"

        # "open_map()"
        :open_map ->
          # "%{...}"
          "open_map()"

        :fun ->
          "fun()"

        :list ->
          "list(:term)"

        # def empty_map(), do: %{map: @map_empty}
        # def list(type), do: list_descr(type, @empty_list, true)

        # {:dynamic, _type} -> "term()"
        # :dynamic -> "term()"
        # {:def_not_found, _type} -> "term()"

        # _ -> "term()"

        # Right now dynamic is not implemented for @assert_type - 20 March 2026
        {:dynamic, type} ->
          if pol == :pos,
            do: type |> descrizing_fun.(),
            else: "dynamic(#{type |> descrizing_fun.()})"

        # :dynamic, {:def_not_found, _} and anything else unresolved
        _ ->
          if pol == :pos, do: "term()", else: "dynamic()"
      end
    end

    renamed_grouped_translated_spec_list
    |> Enum.map(fn group ->
      group
      |> Enum.reduce({[], nil, nil}, fn {line_num, name, inputs, output},
                                        {acc_line_nums, _acc_name, acc_body} ->
        inputs_descr =
          inputs
          |> Enum.reduce("", fn input, acc ->
            if acc == "",
              do: descrizing.(input, :neg, descrizing),
              else: acc <> ", " <> descrizing.(input, :neg, descrizing)
          end)

        output_descr = descrizing.(output, :pos, descrizing)
        body_descr = "(#{inputs_descr} -> #{output_descr})"

        new_acc_line_num = acc_line_nums ++ [line_num]
        new_acc_body = if acc_body == nil, do: body_descr, else: "#{acc_body} and #{body_descr}"

        {new_acc_line_num, name, new_acc_body}
      end)
      |> then(fn {lines, name, form} ->
        counts = group |> Enum.map(fn {_, _, ins, out} -> leaves([out | ins]) end)
        {lines, name, form, Enum.reduce(counts, {0, 0}, &add/2)}
      end)
    end)
  end

  # {gradual, total} type leaves of a translated type: a leaf is gradual when
  # it is unresolved or dynamic, i.e. rendered as `dynamic()` in arguments and
  # as its upper bound in returns. Mirrors the cases of
  # descrize_elixir_types_in_string/1.
  @doc false
  def leaves(types) when is_list(types),
    do: types |> Enum.map(&leaves/1) |> Enum.reduce({0, 0}, &add/2)

  def leaves({:union, {l, r}}), do: leaves([l, r])
  def leaves({:fun, {:all_arity, out}}), do: leaves(out)
  def leaves({:fun, {ins, out}}), do: leaves([out | ins])
  def leaves({:non_empty_list, {content, termination}}), do: leaves([content, termination])
  def leaves({:tuple, types}), do: leaves(types)
  def leaves({:struct, {:__struct_top__, _}}), do: {0, 1}
  # Fields unresolved: rendered as a gradual struct.
  def leaves({:struct, {_name, []}}), do: {1, 1}

  def leaves({:struct, {_name, fields}}),
    do: fields |> Enum.flat_map(&Tuple.to_list/1) |> leaves()

  def leaves({:closed_map, fields}), do: fields |> Enum.flat_map(&Tuple.to_list/1) |> leaves()
  def leaves({:if_set, type}), do: leaves(type)
  def leaves(:...), do: {0, 0}
  def leaves({:dynamic, _}), do: {1, 1}
  def leaves({:interval, _}), do: {0, 1}
  def leaves({:atom, _}), do: {0, 1}

  def leaves(leaf)
      when leaf in [
             :none,
             :term,
             :pid,
             :port,
             :reference,
             :integer,
             :float,
             :atom,
             :binary,
             :bitstring,
             :empty_list,
             :tuple,
             :open_map,
             :fun,
             :list
           ],
      do: {0, 1}

  # :dynamic, {:def_not_found, _} and anything else the renderer widens.
  def leaves(_), do: {1, 1}

  # The leaves leaves/1 counts as gradual, in the same cases.
  @doc false
  def gradual_leaves(types) when is_list(types), do: Enum.flat_map(types, &gradual_leaves/1)
  def gradual_leaves({:union, {l, r}}), do: gradual_leaves([l, r])
  def gradual_leaves({:fun, {:all_arity, out}}), do: gradual_leaves(out)
  def gradual_leaves({:fun, {ins, out}}), do: gradual_leaves([out | ins])
  def gradual_leaves({:non_empty_list, {c, t}}), do: gradual_leaves([c, t])
  def gradual_leaves({:tuple, types}), do: gradual_leaves(types)
  def gradual_leaves({:struct, {:__struct_top__, _}}), do: []
  def gradual_leaves({:struct, {_name, []}} = leaf), do: [leaf]

  def gradual_leaves({:struct, {_name, fields}}),
    do: fields |> Enum.flat_map(&Tuple.to_list/1) |> gradual_leaves()

  def gradual_leaves({:closed_map, fields}),
    do: fields |> Enum.flat_map(&Tuple.to_list/1) |> gradual_leaves()

  def gradual_leaves({:if_set, type}), do: gradual_leaves(type)
  def gradual_leaves(:...), do: []
  def gradual_leaves({:dynamic, _} = leaf), do: [leaf]
  def gradual_leaves({:interval, _}), do: []
  def gradual_leaves({:atom, _}), do: []

  def gradual_leaves(leaf) do
    case leaves(leaf) do
      {0, _} -> []
      _ -> [leaf]
    end
  end

  defp add({g1, t1}, {g2, t2}), do: {g1 + g2, t1 + t2}

  defp flip(:pos), do: :neg
  defp flip(:neg), do: :pos
end
