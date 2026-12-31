defmodule ElixirTypeMigrator.CheckerTest do
  use ExUnit.Case, async: true
  alias ElixirTypeMigrator.Checker

  describe "insert/2" do
    test "puts each form above its spec, indented, and maps lines back" do
      source = """
      defmodule A do
        @spec f(integer()) :: integer()
        def f(x), do: x

        @spec g() :: :ok
        def g, do: :ok
      end\
      """

      {annotated, line_map} =
        Checker.insert(source, [
          %{line: 2, form: "(integer() -> integer())"},
          %{line: 5, form: "(-> :ok)"}
        ])

      assert annotated == """
             defmodule A do
               @assert_type_form (integer() -> integer())
               @spec f(integer()) :: integer()
               def f(x), do: x

               @assert_type_form (-> :ok)
               @spec g() :: :ok
               def g, do: :ok
             end\
             """

      # annotated line => original line
      assert line_map == %{1 => 1, 2 => 2, 3 => 2, 4 => 3, 5 => 4, 6 => 5, 7 => 5, 8 => 6, 9 => 7}
    end
  end

  describe "parse_warnings/1" do
    @output """
    Compiling 1 file (.ex)
        warning: variable "y" is unused (if the variable is not meant to be used, prefix it with an underscore)
        │
      3 │   def f(y), do: :ok
        │         ~
        │
        └─ lib/demo.ex:3:9: Demo.f/1

        warning: asserted return type does not match the function body:

            :error

        the inferred return type is:

            :error

        but @assert_type expects:

            :ok

        type warning found at:
        │
     14 │   def ok(_), do: :error
        │       ~
        │
        └─ lib/demo.ex:14:7: Demo.ok/1

    warning: incompatible types given to Kernel.+/2:

        x + 1

    type warning found at:
    │
    20 │   def inc!(x), do: x + 1
    │
    └─ (demo 0.1.0) lib/demo/sub.ex:20: Demo.Sub.inc!/1

    Generated demo app
    """

    test "keeps only type warnings, with their location" do
      assert [ok, inc] = Checker.parse_warnings(@output)

      assert %{file: "lib/demo.ex", line: 14, module: "Demo", function: "ok", arity: 1} = ok
      assert ok.kind == :finding

      assert ok.message == """
             asserted return type does not match the function body:

                 :error

             the inferred return type is:

                 :error

             but @assert_type expects:

                 :ok\
             """

      assert %{file: "lib/demo/sub.ex", line: 20, module: "Demo.Sub", function: "inc!"} = inc
      assert inc.kind == :finding
    end

    test "marks a return mismatch with an inferred dynamic() body as :dynamic_body" do
      output = """
          warning: asserted return type does not match the function body:

              call(stage, :demand)

          the inferred return type is:

              dynamic()

          but @assert_type expects:

              :forward or :accumulate

          type warning found at:
          │
       12 │   def demand(stage), do: call(stage, :demand)
          │       ~
          │
          └─ lib/gen_stage.ex:12:7: GenStage.demand/1
      """

      assert [%{kind: :dynamic_body}] = Checker.parse_warnings(output)

      # Without patch 0002 a narrower dynamic(...) cannot be told apart: a finding.
      narrower = String.replace(output, "    dynamic()\n", "    dynamic(:error)\n")
      assert [%{kind: :finding}] = Checker.parse_warnings(narrower)
    end

    test "marks a return the fork reports as only dynamically compatible as :dynamic_body" do
      # deploy/patches/0002: a dynamic(X) body not disjoint from the contract.
      output = """
          warning: asserted return type is only dynamically compatible with the function body:

              DateTime.from_unix!(ms, :millisecond)

          the inferred return type is:

              dynamic(%DateTime{})

          but @assert_type expects:

              %DateTime{year: integer()}

          type warning found at:
          │
       12 │   def to_datetime(ms), do: DateTime.from_unix!(ms, :millisecond)
          │       ~
          │
          └─ lib/ecto/uuid.ex:12:7: Ecto.UUID.to_datetime/1
      """

      assert [%{kind: :dynamic_body}] = Checker.parse_warnings(output)

      # The same body disjoint from the contract stays a mismatch: a finding.
      disjoint =
        output
        |> String.replace("is only dynamically compatible with", "does not match")
        |> String.replace("%DateTime{year: integer()}", ":ok")

      assert [%{kind: :finding}] = Checker.parse_warnings(disjoint)
    end
  end

  test "check/3 reports a missing fork without compiling" do
    assert {:error, "no mix in " <> _, ""} =
             Checker.check("test/fixtures/projects/demo", [], elixir_bin: "/nonexistent")
  end

  describe "patch_certifi/1" do
    @describetag :tmp_dir

    @transform """
    cert_file() ->
      AppDir = filename:dirname(filename:dirname(code:which(?MODULE))),
      filename:join([AppDir, "certs_spec", "cacerts.pem"]).
    """

    defp certifi(root, config) do
      dir = Path.join(root, "deps/certifi")
      File.mkdir_p!(Path.join(dir, "src"))
      File.mkdir_p!(Path.join(dir, "certs_spec"))
      File.write!(Path.join(dir, "certs_spec/cacerts.pem"), "pem")
      File.write!(Path.join(dir, "rebar.config"), config)
      File.write!(Path.join(dir, "src/certifi_pt.erl"), @transform)
      Path.join(dir, "src/certifi_pt.erl")
    end

    test "points certifi 2.0.0 at the certificates in deps/, once", %{tmp_dir: dir} do
      transform = certifi(dir, ~s|{extra_src_dirs, ["certs_spec"]}.|)

      assert Checker.patch_certifi(dir) == :patched
      patched = File.read!(transform)
      assert patched =~ ~s|"#{Path.expand(dir)}/deps/certifi/certs_spec/cacerts.pem"|
      refute patched =~ "filename:join"

      assert Checker.patch_certifi(dir) == :unchanged
      assert File.read!(transform) == patched
    end

    test "leaves other versions, and projects without certifi, alone", %{tmp_dir: dir} do
      assert Checker.patch_certifi(dir) == :unchanged
      transform = certifi(dir, "{erl_opts, []}.")
      assert Checker.patch_certifi(dir) == :unchanged
      assert File.read!(transform) == @transform
    end

    test "does not write through a symlink", %{tmp_dir: dir} do
      transform = certifi(Path.join(dir, "original"), ~s|{extra_src_dirs, ["certs_spec"]}.|)
      File.mkdir_p!(Path.join(dir, "work"))
      File.ln_s!(Path.expand(Path.join(dir, "original/deps")), Path.join(dir, "work/deps"))

      assert Checker.patch_certifi(Path.join(dir, "work")) == :unchanged
      assert File.read!(transform) == @transform
    end
  end
end
