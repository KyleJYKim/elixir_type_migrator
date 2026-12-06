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
end
