defmodule ElixirTypeMigrator.MigrateTest do
  use ExUnit.Case, async: true

  @demo "test/fixtures/projects/demo"

  test "annotations/1 translates every spec, located at its spec line" do
    assert [
             %{function: "double", line: 4, form: "(integer() -> integer())"},
             %{function: "next", line: 7, form: "(integer() -> integer())"},
             %{function: "ok", line: 11, form: "(atom() -> :ok)"},
             %{function: "label", line: 14, form: "(atom() -> term())"},
             %{function: "run", line: 19, form: "(dynamic() -> :ok)"}
           ] = ElixirTypeMigrator.annotations(@demo)
  end

  @tag :tmp_dir
  test "a spec for only a shorter arity of a default-argument function is not placed",
       %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "lib/a.ex"), """
    defmodule A do
      @spec run(atom) :: :ok
      def run(x, opts \\\\ []), do: :ok

      @spec dump(atom, term) :: :ok
      @spec dump(atom, term, term) :: :ok
      def dump(type, value, dumper \\\\ nil), do: :ok

      @spec plain(atom) :: :ok
      def plain(x), do: :ok
    end
    """)

    annotations = ElixirTypeMigrator.annotations(dir)
    skipped = for a <- annotations, a.skipped, do: {a.function, a.line}
    # run/2 has no spec of its arity; dump/3 has one, so only the dump/2 spec is dropped.
    assert skipped == [{"run", 2}, {"dump", 5}]

    ElixirTypeMigrator.Checker.annotate(dir, annotations)
    annotated = File.read!(Path.join(dir, "lib/a.ex"))
    assert annotated =~ "@assert_type_form (atom(), term(), term() -> :ok)"
    assert annotated =~ "@assert_type_form (atom() -> :ok)\n  @spec plain"
    refute annotated =~ "@assert_type_form (atom() -> :ok)\n  @spec run"
  end

  @tag :fork
  @tag :tmp_dir
  @tag timeout: 300_000
  test "migrate/2 from source reports where the code breaks its contract", %{tmp_dir: dir} do
    assert {:ok, _annotations, warnings} =
             ElixirTypeMigrator.migrate(@demo, source: :source, work_dir: dir)

    ok = Enum.find(warnings, &(&1.function == "ok"))
    assert %{file: "lib/demo.ex", line: 12, module: "Demo", arity: 1, kind: :finding} = ok
    assert ok.message =~ "but @assert_type expects:\n\n    :ok"

    # label/1 returns String.t(), which is unresolved: no false positive.
    # run/1's body is inferred dynamic(): reported, but not as a finding.
    assert [%{function: "ok"}, %{function: "run", line: 20, kind: :dynamic_body}] =
             Enum.sort_by(warnings, & &1.line)

    # The source itself is untouched.
    refute File.read!(Path.join(@demo, "lib/demo.ex")) =~ "@assert_type_form"
  end
end
