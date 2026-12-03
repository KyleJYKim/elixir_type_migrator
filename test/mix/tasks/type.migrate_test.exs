defmodule Mix.Tasks.Type.MigrateTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  @demo "test/fixtures/projects/demo"

  test "--translate-only lists each translation without compiling" do
    out = capture_io(fn -> Mix.Tasks.Type.Migrate.run([@demo, "--translate-only"]) end)

    assert out =~ "Translated 4 specs in 1 files."
    assert out =~ "lib/demo.ex:11  Demo.ok  (atom() -> :ok)"
  end

  test "refuses a directory without mix.exs" do
    assert_raise Mix.Error, ~r/No mix.exs/, fn -> Mix.Tasks.Type.Migrate.run(["lib"]) end
  end

  @tag :fork
  @tag :tmp_dir
  @tag timeout: 300_000
  test "lists each warning with its function, contract and message", %{tmp_dir: dir} do
    out = capture_io(fn -> Mix.Tasks.Type.Migrate.run([@demo, "--work-dir", dir]) end)

    assert out =~ "Demo.ok/1  lib/demo.ex:12"
    assert out =~ "contract: @assert_type_form (atom() -> :ok)"
    assert out =~ "1 type warnings (1 on functions with a contract, 0 elsewhere)."
  end
end
