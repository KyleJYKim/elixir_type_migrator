defmodule Mix.Tasks.Type.MigrateTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  @demo "test/fixtures/projects/demo"

  test "--source source --translate-only lists each translation without compiling" do
    out =
      capture_io(fn ->
        Mix.Tasks.Type.Migrate.run([@demo, "--source", "source", "--translate-only"])
      end)

    assert out =~ "Translated 5 specs in 1 files."
    assert out =~ "lib/demo.ex:11  Demo.ok  (atom() -> :ok)"
  end

  test "refuses a directory without mix.exs" do
    assert_raise Mix.Error, ~r/No mix.exs/, fn -> Mix.Tasks.Type.Migrate.run(["lib"]) end
  end

  @tag :fork
  @tag :tmp_dir
  @tag timeout: 300_000
  test "--source source lists each warning with its function, contract and message",
       %{tmp_dir: dir} do
    out =
      capture_io(fn ->
        Mix.Tasks.Type.Migrate.run([@demo, "--source", "source", "--work-dir", dir])
      end)

    assert out =~ "Demo.ok/1  lib/demo.ex:12"
    assert out =~ "contract: @assert_type_form (atom() -> :ok)"
    assert out =~ "Dynamic bodies"
    assert out =~ "  Demo.run/1  lib/demo.ex:20"
    assert out =~ "1 findings, 1 dynamic bodies."

    assert out =~
             "Unresolved (gradual dynamic()): 2 of 10 type leaves (20.0%), in 2 of 5 contracts (40.0%)."
  end

  @tag :fork
  @tag :tmp_dir
  @tag timeout: 300_000
  test "by default reads the compiled project", %{tmp_dir: dir} do
    out = capture_io(fn -> Mix.Tasks.Type.Migrate.run([@demo, "--work-dir", dir]) end)

    assert out =~ "reading its typespecs from the beams"

    assert out =~
             "Unresolved (gradual dynamic()): 1 of 10 type leaves (10.0%), in 1 of 5 contracts (20.0%)."

    assert out =~ "1 findings, 1 dynamic bodies."
  end

  test "--source rejects anything but source or beam" do
    assert_raise Mix.Error, ~r/--source must be beam or source/, fn ->
      Mix.Tasks.Type.Migrate.run([@demo, "--source", "dll"])
    end
  end
end
