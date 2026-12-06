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

  @tag :fork
  @tag :tmp_dir
  @tag timeout: 300_000
  test "migrate/2 reports where the code breaks its contract", %{tmp_dir: dir} do
    assert {:ok, _annotations, warnings} = ElixirTypeMigrator.migrate(@demo, work_dir: dir)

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
