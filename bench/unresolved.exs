# Lists the types that stay unresolved (gradual) over the corpus, from source
# (v1) and from beams (v3), using the work dirs bench/baseline.exs left behind:
# tmp/corpus_work/ (v1, with deps fetched) and tmp/corpus_work_v3/ (v3, compiled).
#
#   TYPE_MIGRATOR_ELIXIR_BIN=/path/to/fork/bin mix run bench/unresolved.exs [OUT.json]
#
# Counts every translated contract, placed or not, like the baseline does.

defmodule Unresolved do
  alias ElixirTypeMigrator.{Emitter, Source}
  alias ElixirTypeMigrator.Translator.{SpecTranslator, TypeTranslator}

  @root Path.expand("..", __DIR__)

  def run(args) do
    corpus = @root |> Path.join("bench/corpus.exs") |> Code.eval_file() |> elem(0)

    rows =
      for {name, _, _} <- corpus, mode <- [:source, :beam] do
        IO.puts("== #{name} (#{mode})")
        %{library: name, mode: mode, leaves: leaves(mode, name)}
      end

    out = List.first(args) || Path.join(@root, "tmp/unresolved.json")
    File.write!(out, Jason.encode!(rows, pretty: true))
    IO.puts("Wrote #{out}.")
  end

  defp leaves(:source, name) do
    dir = Path.join([@root, "tmp/corpus_work", name])

    types =
      dir
      |> Source.discover_files(include_deps: true)
      |> Source.read_all()
      |> TypeTranslator.process()

    dir
    |> Source.discover_files()
    |> Enum.flat_map(fn path ->
      case Source.read(path) do
        {:ok, ast} -> contract_leaves(ast, types)
        :error -> []
      end
    end)
  end

  defp leaves(:beam, name) do
    dir = Path.join([@root, "tmp/corpus_work_v3", name])
    lib = Path.join([dir, "_build", "dev", "lib"])
    deps = MapSet.new(with {:ok, ds} <- File.ls(Path.join(dir, "deps")), do: ds, else: (_ -> []))
    ebins = Path.wildcard(Path.join(lib, "*/ebin"))
    own = Enum.reject(ebins, &MapSet.member?(deps, &1 |> Path.dirname() |> Path.basename()))
    bin = System.fetch_env!("TYPE_MIGRATOR_ELIXIR_BIN")
    elixir = Path.wildcard(Path.join([bin, "..", "lib", "*", "ebin"]))
    otp = Path.wildcard(Path.join(:code.root_dir(), "lib/*/ebin"))

    own = own |> Source.Beam.beam_files() |> Source.Beam.read_all()
    table = Source.Beam.read_closure(own, ebins ++ elixir ++ otp)
    types = TypeTranslator.process(Enum.map(table, & &1.ast))

    # Only modules compiled from the project's own files, as beam_annotations does.
    own
    |> Enum.filter(&(&1.source && String.starts_with?(&1.source, physical(dir))))
    |> Enum.flat_map(&contract_leaves(&1.ast, types))
  end

  defp physical(dir) do
    {path, 0} = System.cmd("pwd", ["-P"], cd: dir)
    String.trim(path)
  end

  defp contract_leaves(ast, types) do
    ast
    |> SpecTranslator.process()
    |> then(&Emitter.process(:gradual_leaves, &1, types))
    |> Enum.reject(fn {_, {_, f}, _} ->
      String.starts_with?(f, "__") and String.ends_with?(f, "__")
    end)
    |> Enum.map(fn {_lines, {module, function}, leaves} ->
      %{contract: "#{module}.#{function}", leaves: Enum.map(leaves, &label(&1, module))}
    end)
  end

  # A readable name for a gradual leaf, and its kind.
  defp label({:def_not_found, {modules, name}}, _m) when is_list(modules),
    do: %{kind: "remote", type: "#{Enum.join(modules, ".")}.#{name}()"}

  defp label({:def_not_found, {{modules, name}, args}}, _m) when is_list(modules),
    do: %{kind: "remote", type: "#{Enum.join(modules, ".")}.#{name}/#{length(args)}"}

  defp label({:def_not_found, {name, args}}, m) when is_list(args),
    do: %{kind: "local", type: "#{m}: #{name}/#{length(args)}"}

  # iolist() expands one level and leaves its inner iolist raw (__last_iolist__
  # in Utils.parse/2), so that leaf is the recursion cut-off, not a missing type.
  # iolist is built in, so no module can define its own.
  defp label({:def_not_found, :iolist}, _m), do: %{kind: "recursive", type: "iolist()"}

  defp label({:def_not_found, name}, m), do: %{kind: "local", type: "#{m}: #{name}()"}

  defp label({:struct, {name, []}}, _m),
    do: %{kind: "struct without fields", type: "%#{inspect_name(name)}{}"}

  defp label(:dynamic, _m), do: %{kind: "recursive or var", type: "dynamic"}
  # An Erlang record, translated as dynamic(tuple()) (Utils.translate/2).
  defp label({:dynamic, :tuple}, _m), do: %{kind: "Erlang record", type: "dynamic(tuple())"}
  defp label({:dynamic, _}, _m), do: %{kind: "written dynamic()", type: "dynamic(...)"}
  defp label(other, _m), do: %{kind: "other", type: inspect(other, limit: 6)}

  defp inspect_name(name) when is_list(name), do: Enum.join(name, ".")
  defp inspect_name(name), do: to_string(name)
end

Unresolved.run(System.argv())
