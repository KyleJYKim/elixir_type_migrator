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

  describe "untrusted input" do
    # Names no module in the VM uses, so the parser would have to create them.
    defp fresh, do: "zq_#{System.unique_integer([:positive])}"

    test "unknown names are restored in the output" do
      {a, m, tag, b} = {fresh(), "Zq" <> fresh(), fresh(), fresh()}

      assert {:ok, %{translation: translation, unresolved: unresolved}} =
               t("@type #{a} :: #{m}.t() | :#{tag}\n@spec f(#{a}, #{b}) :: :ok")

      assert translation =~ ":#{tag}"
      assert unresolved == ["#{m}.t()", "#{b}()"]
    end

    test "quoted atoms and placeholder-shaped names survive" do
      assert {:ok, %{translation: translation, unresolved: ["Etm0q.t()", "etm3q()"]}} =
               t(~S{@spec f(:"foo bar zq", etm3q) :: Etm0q.t})

      assert translation =~ ~S(:"foo bar zq")
    end

    test "too many distinct unknown names is an error" do
      args = Enum.map_join(1..300, ", ", fn _ -> fresh() end)
      assert {:error, "syntax error: too many distinct names" <> _} = t("@spec f(#{args}) :: :ok")
    end
  end
end

defmodule ElixirTypeMigrator.TranslateSpecAtomTest do
  # Counts atoms VM-wide, so it must not run alongside other tests.
  use ExUnit.Case, async: false

  defp fresh, do: "zq_#{System.unique_integer([:positive])}"

  defp fresh_spec do
    {a, m, tag} = {fresh(), "Zq" <> fresh(), fresh()}
    "@type #{a} :: #{m}.t() | :#{tag}\n@spec #{fresh()}(#{a}, #{fresh()}) :: x when x: #{a}"
  end

  test "untrusted input does not grow the atom table" do
    # Warm up: the first runs may load code and intern the placeholder pool.
    for _ <- 1..20, do: ElixirTypeMigrator.translate_spec(fresh_spec())
    before = :erlang.system_info(:atom_count)
    for _ <- 1..500, do: assert({:ok, _} = ElixirTypeMigrator.translate_spec(fresh_spec()))
    assert :erlang.system_info(:atom_count) == before
  end
end
