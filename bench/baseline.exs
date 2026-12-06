# Runs elixir_type_migrator over the corpus in bench/corpus.exs and writes the
# results to docs/baseline.md and docs/baseline.json.
#
#   TYPE_MIGRATOR_ELIXIR_BIN=/path/to/fork/bin mix run bench/baseline.exs [NAME ...]
#
# Libraries are cloned into tmp/corpus/ (reused between runs); the checker's
# work dirs live in tmp/corpus_work/. With names given, only those run, and
# their rows replace the ones already in docs/baseline.json. `--render` only
# rewrites docs/baseline.md from docs/baseline.json.

defmodule Baseline do
  @root Path.expand("..", __DIR__)
  @json Path.join(@root, "docs/baseline.json")
  @md Path.join(@root, "docs/baseline.md")

  # Re-renders docs/baseline.md from docs/baseline.json, checking nothing.
  def run(["--render"]) do
    %{"meta" => meta, "libraries" => rows} = @json |> File.read!() |> Jason.decode!()
    File.write!(@md, markdown(meta, rows))
    IO.puts("Wrote #{Path.relative_to(@md, @root)}.")
  end

  def run(only) do
    corpus =
      @root
      |> Path.join("bench/corpus.exs")
      |> Code.eval_file()
      |> elem(0)
      |> Enum.filter(fn {name, _, _} -> only == [] or name in only end)

    rows = Enum.map(corpus, &measure/1)

    previous =
      case File.read(@json) do
        {:ok, json} -> Jason.decode!(json)["libraries"]
        _ -> []
      end

    names = Enum.map(rows, & &1.name)
    kept = Enum.reject(previous, &(&1["name"] in names))
    rows = Enum.sort_by(kept ++ Enum.map(rows, &stringify/1), & &1["name"])

    meta = %{
      "translator_version" => to_string(Application.spec(:elixir_type_migrator, :vsn)),
      "fork" => fork_sha(),
      "date" => Date.utc_today() |> Date.to_iso8601()
    }

    File.write!(
      @json,
      Jason.encode!(%{"meta" => meta, "libraries" => rows}, pretty: true) <> "\n"
    )

    File.write!(@md, markdown(meta, rows))
    IO.puts("\nWrote #{Path.relative_to(@md, @root)} and #{Path.relative_to(@json, @root)}.")
  end

  defp measure({name, url, tag}) do
    dir = Path.join([@root, "tmp/corpus", name])
    work_dir = Path.join([@root, "tmp/corpus_work", name])
    IO.puts("== #{name} #{tag}")

    unless File.dir?(dir) do
      {_, 0} =
        System.cmd("git", ["clone", "-q", "--depth", "1", "--branch", tag, url, dir],
          stderr_to_stdout: true
        )
    end

    started = System.monotonic_time(:second)
    annotations = ElixirTypeMigrator.annotations(dir)
    share = ElixirTypeMigrator.gradual_share(annotations)
    skipped = Enum.count(annotations, & &1.skipped)
    base = %{name: name, tag: tag, skipped: skipped} |> Map.merge(share)

    result =
      case ElixirTypeMigrator.Checker.check(dir, annotations, work_dir: work_dir) do
        {:ok, warnings} ->
          %{
            status: "ok",
            findings: Enum.count(warnings, &(&1.kind == :finding)),
            dynamic_bodies: Enum.count(warnings, &(&1.kind == :dynamic_body))
          }

        {:error, reason, _output} ->
          IO.puts("   check failed: #{reason}")
          %{status: "error: " <> reason, findings: nil, dynamic_bodies: nil}
      end

    row = base |> Map.merge(result) |> Map.put(:seconds, System.monotonic_time(:second) - started)

    IO.puts(
      "   #{inspect(Map.take(row, [:contracts, :gradual, :leaves, :findings, :dynamic_bodies]))}"
    )

    row
  end

  defp stringify(row), do: Map.new(row, fn {k, v} -> {to_string(k), v} end)

  defp fork_sha do
    with bin when is_binary(bin) <- System.get_env("TYPE_MIGRATOR_ELIXIR_BIN"),
         {sha, 0} <-
           System.cmd("git", ["-C", Path.join(bin, ".."), "rev-parse", "--short=12", "HEAD"],
             stderr_to_stdout: true
           ) do
      String.trim(sha)
    else
      _ -> "unknown"
    end
  end

  defp markdown(meta, rows) do
    header = """
    # Baseline (v1)

    `mix run bench/baseline.exs` over the libraries in `bench/corpus.exs`. Translator
    #{meta["translator_version"]}, fork #{meta["fork"]}, run on #{meta["date"]}.

    - **Unresolved leaves**: type leaves the translation could not resolve, so gradual
      `dynamic()` in arguments and their upper bound in returns (v3's target: fewer). Leaves
      are counted after local types are expanded, so a contract over `Plug.Conn.t()` counts
      every field of the struct; **contracts with one** is the size-independent companion.
    - **Not placed**: contracts whose `@spec` covers only a shorter arity of a function with
      default arguments; the fork annotates the full arity only, so they are not checked.
    - **Findings**: contract violations; **dynamic bodies**: return mismatches whose body is
      inferred exactly `dynamic()`, rejected by the fork's strict return check.

    | Library | Tag | Contracts | Not placed | Unresolved leaves | Contracts with one | Findings | Dynamic bodies |
    |---|---|--:|--:|--:|--:|--:|--:|
    """

    lines =
      Enum.map(rows, fn r ->
        "| #{r["name"]} | #{r["tag"]} | #{r["contracts"]} | #{r["skipped"]} | " <>
          "#{r["gradual"]} / #{r["leaves"]} (#{pct(r["gradual"], r["leaves"])}) | " <>
          "#{r["gradual_contracts"]} (#{pct(r["gradual_contracts"], r["contracts"])}) | " <>
          "#{r["findings"] || "—"} | #{r["dynamic_bodies"] || "—"} |"
      end)

    total = fn key -> rows |> Enum.map(&(&1[key] || 0)) |> Enum.sum() end

    totals =
      "| **Total** | | #{total.("contracts")} | #{total.("skipped")} | " <>
        "#{total.("gradual")} / #{total.("leaves")} (#{pct(total.("gradual"), total.("leaves"))}) | " <>
        "#{total.("gradual_contracts")} (#{pct(total.("gradual_contracts"), total.("contracts"))}) | " <>
        "#{total.("findings")} | #{total.("dynamic_bodies")} |"

    errors =
      for r <- rows, r["status"] != "ok", do: "- #{r["name"]}: #{r["status"]}"

    footer =
      if errors == [], do: "", else: "\nNot checked:\n\n" <> Enum.join(errors, "\n") <> "\n"

    header <> Enum.join(lines ++ [totals], "\n") <> "\n" <> footer
  end

  defp pct(_, 0), do: "0%"
  defp pct(n, total), do: "#{Float.round(100 * n / total, 1)}%"
end

Baseline.run(System.argv())
