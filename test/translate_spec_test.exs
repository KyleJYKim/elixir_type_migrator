defmodule ElixirTypeMigrator.TranslateSpecTest do
  use ExUnit.Case, async: true

  defp t(text), do: ElixirTypeMigrator.translate_spec(text)

  test "lists the type references the input does not define" do
    assert {:ok, %{unresolved: ["String.t()", "foo()"]}} =
             t("@type id :: integer\n@spec f(id, foo) :: :ok | {:error, String.t()}")

    assert {:ok, %{unresolved: [":erlang.timestamp()"]}} =
             t("@spec f(:erlang.timestamp()) :: map")

    assert {:ok, %{unresolved: ["bar()", "Baz.t()"]}} =
             t("@type t(a) :: {a, bar}\n@spec f(t(integer)) :: %{required(:k) => Baz.t()}")
  end

  test "does not count the function name, argument labels, guard variables or syntax" do
    assert {:ok, %{unresolved: []}} = t("@spec f(x) :: x when x: term")
    assert {:ok, %{unresolved: ["stage()"]}} = t("@spec sync(stage, msg :: term) :: :ok")
    assert {:ok, %{unresolved: []}} = t("@spec f(1..10, [atom], <<_::8>>) :: (-> :ok)")
  end

  test "errors" do
    assert {:error, "syntax error: " <> _} = t("@spec f(")
    assert {:error, "no @spec found"} = t("x = 1")

    assert {:error, "expected the @specs of one function"} =
             t("@spec f() :: :ok\n@spec g() :: :ok")
  end
end
