defmodule ElixirTypeMigrator.EmitterTest do
  use ExUnit.Case, async: true
  alias ElixirTypeMigrator.{Emitter, Source}
  alias ElixirTypeMigrator.Translator.{SpecTranslator, TypeTranslator}

  # Renders the @assert_type_form for each spec in `source`.
  defp forms(source) do
    {:ok, ast} = Source.parse(source)
    types = TypeTranslator.process([ast])

    :descrize_assert
    |> Emitter.process(SpecTranslator.process(ast), types)
    |> Enum.map(fn {_lines, {_m, f}, form, _counts} -> {f, form} end)
  end

  describe "unresolved types (here Remote.t(), defined in no visited module)" do
    test "stay dynamic() in arguments, so the body is not over-constrained" do
      assert [{"f", "(dynamic() -> :ok)"}] =
               forms("defmodule A, do: @spec f(Remote.t()) :: :ok")
    end

    test "become term() in returns, where the fork checks strict subtyping" do
      assert [{"f", "(atom() -> term())"}] =
               forms("defmodule A, do: @spec f(atom()) :: Remote.t()")
    end

    test "become term() when nested in a return" do
      assert [{"f", "(atom() -> {:ok, term()} or :error)"}] =
               forms("defmodule A, do: @spec f(atom()) :: {:ok, Remote.t()} | :error")
    end

    test "flip polarity inside function types" do
      # The callback's argument is a return position of f, and vice versa.
      assert [{"f", "((term() -> dynamic()) -> (dynamic() -> term()))"}] =
               forms(
                 "defmodule A, do: @spec f((Remote.t() -> Remote.t())) :: (Remote.t() -> Remote.t())"
               )
    end
  end

  describe "recursion is per definition: {module, name, arity}" do
    test "a same-named type in another module is not recursion" do
      source = """
      defmodule B do
        @type t :: integer()
        @type p(x) :: {x}
      end

      defmodule A do
        @type t :: B.t() | :a
        @type p(x) :: B.p(x) | :a
        @spec f(t()) :: :ok
        @spec g(p(atom())) :: :ok
      end
      """

      assert [{"f", "(integer() or :a -> :ok)"}, {"g", "({atom()} or :a -> :ok)"}] =
               forms(source)
    end

    test "a type referring to itself stays dynamic()" do
      source = """
      defmodule A do
        @type tree :: {integer(), [tree()]}
        @type rtree(x) :: {x, [A.rtree(x)]}
        @spec f(tree()) :: :ok
        @spec g(rtree(atom())) :: :ok
      end
      """

      assert [
               {"f",
                "({integer(), empty_list() or non_empty_list(dynamic(), empty_list())} -> :ok)"},
               {"g", "({atom(), empty_list() or non_empty_list(dynamic(), empty_list())} -> :ok)"}
             ] = forms(source)
    end

    test "a cycle through parameterised remote types stays dynamic() and terminates" do
      # B.s -> C.r -> B.s never passes back through A.t, the type being defined.
      source = """
      defmodule B, do: @type(s(x) :: C.r(x) | x)
      defmodule C, do: @type(r(x) :: {B.s(x)})

      defmodule A do
        @type t :: B.s(integer())
        @spec f(t()) :: :ok
      end
      """

      assert [{"f", "({dynamic()} or integer() -> :ok)"}] = forms(source)
    end
  end

  describe "gradual leaf counts" do
    defp counts(source) do
      {:ok, ast} = Source.parse(source)
      types = TypeTranslator.process([ast])

      :descrize_assert
      |> Emitter.process(SpecTranslator.process(ast), types)
      |> Enum.map(fn {_lines, {_m, f}, _form, counts} -> {f, counts} end)
    end

    test "count unresolved leaves in arguments and returns" do
      assert [{"f", {0, 3}}] = counts("defmodule A, do: @spec f(integer, atom) :: :ok")
      assert [{"f", {1, 2}}] = counts("defmodule A, do: @spec f(Remote.t()) :: :ok")

      assert [{"f", {2, 4}}] =
               counts("defmodule A, do: @spec f(atom()) :: {:ok, Remote.t()} | Remote.t()")
    end

    test "negative integer literals are resolved, not a local type -/1" do
      source = """
      defmodule A do
        @type sign :: 1 | -1
        @spec f(sign()) :: :ok
        @spec g(-5..-1) :: :ok
      end
      """

      assert [{"f", {0, 3}}, {"g", {0, 2}}] = counts(source)
    end

    test "resolve local types before counting" do
      source = """
      defmodule A do
        @type id :: integer | atom
        @spec f(id) :: :ok
      end
      """

      assert [{"f", {0, 3}}] = counts(source)
    end

    test "sum over the specs of one function" do
      source = """
      defmodule A do
        @spec f(integer) :: :ok
        @spec f(Remote.t()) :: :error
      end
      """

      assert [{"f", {1, 4}}] = counts(source)
    end
  end

  describe "`when` constraints are substituted transitively" do
    test "constraints that refer to other constraints resolve" do
      source = """
      defmodule A do
        @spec f((-> acc), fun) :: :ok when fun: (acc -> ret), ret: {:cont, acc}, acc: integer()
      end
      """

      assert [{"f", "(( -> integer()), (integer() -> {:cont, integer()}) -> :ok)"}] =
               forms(source)
    end

    test "constraints inside tuples and function arguments resolve" do
      source = """
      defmodule A do
        @spec f({acc, acc}, (acc -> :ok)) :: :ok when acc: integer()
      end
      """

      assert [{"f", "({integer(), integer()}, (integer() -> :ok) -> :ok)"}] = forms(source)
    end

    test "a constraint that reaches itself is recursion and stays dynamic()" do
      source = """
      defmodule A do
        @spec f(a) :: :ok when a: {:node, a}
      end
      """

      assert [{"f", "({:node, dynamic()} -> :ok)"}] = forms(source)
    end

    test "a type variable (`var`) stays dynamic()" do
      source = """
      defmodule A do
        @spec f(x) :: :ok when x: var
      end
      """

      assert [{"f", "(dynamic() -> :ok)"}] = forms(source)
    end
  end
end
