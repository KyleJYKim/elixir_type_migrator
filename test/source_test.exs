defmodule ElixirTypeMigrator.SourceTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias ElixirTypeMigrator.Source

  @moduletag :tmp_dir

  test "discover_files/2 skips deps, _build and test unless deps are asked for", %{tmp_dir: dir} do
    for rel <- ~w(lib/a.ex lib/sub/b.ex deps/dep/lib/c.ex _build/d.ex test/e.ex lib/f.exs) do
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "")
    end

    rel = fn paths -> Enum.map(paths, &Path.relative_to(&1, dir)) end

    assert rel.(Source.discover_files(dir)) == ["lib/a.ex", "lib/sub/b.ex"]

    assert rel.(Source.discover_files(dir, include_deps: true)) ==
             ["deps/dep/lib/c.ex", "lib/a.ex", "lib/sub/b.ex"]
  end

  test "read/1 returns :error and logs for unparsable or missing files", %{tmp_dir: dir} do
    bad = Path.join(dir, "bad.ex")
    File.write!(bad, "defmodule A do")

    assert capture_log(fn -> assert Source.read(bad) == :error end) =~ "Skipping"

    assert capture_log(fn -> assert Source.read(Path.join(dir, "nope.ex")) == :error end) =~
             "Skipping"
  end

  test "read_all/1 keeps only the files that parse", %{tmp_dir: dir} do
    good = Path.join(dir, "good.ex")
    File.write!(good, "defmodule A, do: @spec f() :: :ok")

    capture_log(fn ->
      assert [{:defmodule, _, _}] = Source.read_all([good, Path.join(dir, "nope.ex")])
    end)
  end
end
