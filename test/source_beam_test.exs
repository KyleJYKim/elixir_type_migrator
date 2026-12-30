defmodule ElixirTypeMigrator.SourceBeamTest do
  # Changes a global compiler option while compiling its sample.
  use ExUnit.Case, async: false

  alias ElixirTypeMigrator.{Emitter, Source}
  alias ElixirTypeMigrator.Translator.{SpecTranslator, TypeTranslator}

  @source """
  defmodule ElixirTypeMigrator.SourceBeamTest.Sample do
    @type id :: pos_integer()
    @type pair :: {atom(), String.t()}

    @spec fetch(id(), URI.t()) :: {:ok, pair()} | :error
    def fetch(_id, _uri), do: :error

    @spec port(:inet.port_number()) :: [opt: boolean()]
    def port(_), do: []

    @spec host(:inet.hostname()) :: :inet.hostent()
    def host(_), do: nil
  end
  """

  # Compiles @source and writes its beam into tmp_dir. `mix test` turns
  # debug_info off for code compiled at runtime; beams need it for typespecs.
  defp beam!(dir) do
    previous = Code.compiler_options()[:debug_info]
    Code.put_compiler_option(:debug_info, true)

    [{module, binary}] =
      try do
        Code.compile_string(@source, Path.join(dir, "sample.ex"))
      after
        Code.put_compiler_option(:debug_info, previous)
      end

    :code.purge(module)
    :code.delete(module)
    path = Path.join(dir, "#{module}.beam")
    File.write!(path, binary)
    path
  end

  defp forms(asts, table_asts) do
    types = TypeTranslator.process(table_asts)

    Enum.flat_map(asts, fn ast ->
      ast
      |> SpecTranslator.process()
      |> then(&Emitter.process(:descrize_assert, &1, types))
      |> Enum.map(fn {lines, {_m, f}, form, _counts} -> {f, lines, form} end)
    end)
  end

  @tag :tmp_dir
  test "reads specs and types with their source lines", %{tmp_dir: dir} do
    assert [%{module: module, source: source, ast: ast}] = Source.Beam.read(beam!(dir))
    assert module == ElixirTypeMigrator.SourceBeamTest.Sample
    assert source == Path.join(dir, "sample.ex")

    {:ok, parsed} = Source.parse(@source)
    from_beam = forms([ast], [ast])
    from_source = forms([parsed], [parsed])

    # Same contracts, on the same lines, as reading the source.
    assert Enum.map(from_beam, &elem(&1, 1)) == [[5], [8], [11]]
    assert from_beam == from_source
  end

  @tag :tmp_dir
  test "resolves types from other modules' beams, which source cannot see", %{tmp_dir: dir} do
    [%{ast: ast}] = Source.Beam.read(beam!(dir))
    elixir = Path.join(:code.lib_dir(:elixir), "ebin")
    stdlib = Enum.map([:kernel, :stdlib], &Path.join(:code.lib_dir(&1), "ebin"))
    deps = Source.Beam.beam_files([elixir | stdlib]) |> Source.Beam.read_all()

    assert [{"fetch", _, fetch}, {"port", _, port}, {"host", _, host}] =
             forms([ast], [ast | Enum.map(deps, & &1.ast)])

    # String.t() and URI.t() resolve from Elixir's beams...
    refute fetch =~ "dynamic()"
    assert fetch =~ ":__struct__ => :\"Elixir.URI\""
    # ...and :inet.port_number() from OTP's.
    assert port =~ "(integer() ->"
    # Erlang's string() is a charlist; a record(:hostent) is a tuple whose fields
    # typespecs do not carry, so tuple() here in the return.
    assert host ==
             "(atom() or empty_list() or non_empty_list(integer(), empty_list()) -> tuple())"
  end

  test "normalizes module atoms and 2-tuples to the source parser's shapes" do
    quoted = {:%, [], [URI, {{:., [], [String, :t]}, [], []}]}

    assert Source.Beam.normalize(quoted) ==
             {:%, [],
              [
                {:__aliases__, [], [:URI]},
                {{:., [], [{:__aliases__, [], [:String]}, :t]}, [], []}
              ]}

    assert Source.Beam.normalize({{:., [], [:inet, :port_number]}, [], []}) ==
             {{:., [], [:inet, :port_number]}, [], []}

    assert Source.Beam.normalize({:{}, [], [:a, :b]}) == {:a, :b}
    assert Source.Beam.normalize({:{}, [], [:a, :b, :c]}) == {:{}, [], [:a, :b, :c]}
  end
end
