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

  describe "several projects" do
    @describetag :tmp_dir

    defp records(file), do: file |> File.stream!() |> Enum.map(&Jason.decode!/1)

    test "a failing project is recorded and the next one still runs", %{tmp_dir: dir} do
      results = Path.join(dir, "out/results.jsonl")
      argv = ["lib", @demo, "--source", "source", "--translate-only", "--results", results]

      capture_io(:stderr, fn ->
        out = capture_io(fn -> Mix.Tasks.Type.Migrate.run(argv) end)
        assert out =~ "1 of 2 projects checked."
      end)

      assert [failed, ok] = records(results)
      assert %{"status" => "error", "dependency" => nil} = failed
      assert failed["project"] == Path.expand("lib")
      assert failed["reason"] =~ "No mix.exs"
      assert %{"status" => "ok", "contracts" => 5, "findings" => nil} = ok
    end

    test "without --results the run finishes, then fails" do
      argv = ["lib", @demo, "--source", "source", "--translate-only"]

      capture_io(:stderr, fn ->
        out =
          capture_io(fn ->
            assert_raise Mix.Error, ~r/Failed:\n.*lib/, fn -> Mix.Tasks.Type.Migrate.run(argv) end
          end)

        assert out =~ "Translated 5 specs in 1 files."
      end)
    end

    test "a crash in one project is recorded", %{tmp_dir: dir} do
      results = Path.join(dir, "results.jsonl")
      File.write!(Path.join(dir, "mix.exs"), "")
      File.mkdir_p!(Path.join(dir, "lib"))
      File.write!(Path.join(dir, "lib/bad.ex"), <<"# not UTF-8: ", 255>>)
      argv = [dir, @demo, "--source", "source", "--translate-only", "--results", results]

      capture_io(:stderr, fn ->
        capture_io(fn -> Mix.Tasks.Type.Migrate.run(argv) end)
      end)

      assert [%{"status" => "error", "reason" => "crashed: " <> _}, %{"status" => "ok"}] =
               records(results)
    end

    test "deletes the default work dir unless told to keep it", %{tmp_dir: dir} do
      project = Path.join(dir, "demo")
      File.cp_r!(@demo, project)
      default = ElixirTypeMigrator.Checker.default_work_dir(project)
      given = Path.join(dir, "given")
      on_exit(fn -> File.rm_rf!(default) end)

      run = fn extra ->
        for d <- [default, given], do: File.mkdir_p!(Path.join(d, "_build"))
        results = Path.join(dir, "results.jsonl")
        argv = [project, "--source", "source", "--translate-only", "--results", results]
        capture_io(fn -> Mix.Tasks.Type.Migrate.run(argv ++ extra) end)
        {File.dir?(default), File.dir?(given)}
      end

      assert run.([]) == {false, true}
      assert run.(["--keep-work-dirs"]) == {true, true}
      assert run.(["--work-dir", given]) == {true, true}
      assert File.regular?(Path.join(project, "mix.exs"))
    end

    test "refuses a shared --work-dir" do
      assert_raise Mix.Error, ~r/single PROJECT_DIR/, fn ->
        Mix.Tasks.Type.Migrate.run([@demo, "lib", "--work-dir", "x"])
      end
    end

    @tag :fork
    @tag timeout: 300_000
    test "a build failure names the dependency and keeps the output", %{tmp_dir: dir} do
      results = Path.join(dir, "results.jsonl")
      project = Path.join(dir, "broken")
      File.mkdir_p!(Path.join(project, "bad_dep/lib"))

      File.write!(Path.join(project, "mix.exs"), """
      defmodule Broken.MixProject do
        use Mix.Project
        def project, do: [app: :broken, version: "0.1.0", deps: [{:bad_dep, path: "bad_dep"}]]
      end
      """)

      File.write!(Path.join(project, "bad_dep/mix.exs"), """
      defmodule BadDep.MixProject do
        use Mix.Project
        def project, do: [app: :bad_dep, version: "0.1.0"]
      end
      """)

      File.write!(Path.join(project, "bad_dep/lib/bad.ex"), ~s|raise "does not build"|)

      capture_io(:stderr, fn ->
        capture_io(fn -> Mix.Tasks.Type.Migrate.run([project, @demo, "--results", results]) end)
      end)

      assert [failed, ok] = records(results)
      assert %{"status" => "error", "dependency" => "bad_dep"} = failed
      assert failed["reason"] =~ "mix compile exited with status 1"
      assert failed["output"] =~ "does not build"
      assert %{"status" => "ok", "findings" => 1, "dynamic_bodies" => 1} = ok

      verdicts = Map.new(ok["specs"], &{{&1["function"], &1["arity"]}, &1["verdict"]})
      assert %{{"ok", 1} => "fail", {"run", 1} => "dynamic"} = verdicts
      assert Enum.count(verdicts, fn {_, v} -> v == "pass" end) == 3
    end
  end
end
