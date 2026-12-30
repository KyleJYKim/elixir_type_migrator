# Runs elixir_type_migrator over the corpus in bench/corpus.exs and writes the
# results to docs/baseline.md and docs/baseline.json.
#
#   TYPE_MIGRATOR_ELIXIR_BIN=/path/to/fork/bin mix run bench/baseline.exs [NAME ...]
#
# Libraries are cloned into tmp/corpus/ (reused between runs); the checker's
# work dirs live in tmp/corpus_work/. With names given, only those run, and
# their rows replace the ones already in docs/baseline.json. `--render` only
# rewrites docs/baseline.md from docs/baseline.json.
#
# `--source beam` measures v3 instead (specs and types read from the compiled
# project) and writes docs/baseline-v3.md and .json, compared with v1.

defmodule Baseline do
  @root Path.expand("..", __DIR__)

  def run(["--source", "beam" | rest]), do: with_mode(:beam, rest)
  def run(rest), do: with_mode(:source, rest)

  defp with_mode(mode, rest) do
    :persistent_term.put({__MODULE__, :mode}, mode)
    run_mode(rest)
  end

  defp mode, do: :persistent_term.get({__MODULE__, :mode})

  defp json_path(mode),
    do:
      Path.join(@root, if(mode == :beam, do: "docs/baseline-v3.json", else: "docs/baseline.json"))

  defp md_path(mode),
    do: Path.join(@root, if(mode == :beam, do: "docs/baseline-v3.md", else: "docs/baseline.md"))

  # Re-renders the markdown from the JSON, checking nothing.
  defp run_mode(["--render"]) do
    %{"meta" => meta, "libraries" => rows} = json_path(mode()) |> File.read!() |> Jason.decode!()
    File.write!(md_path(mode()), markdown(meta, rows))
    IO.puts("Wrote #{Path.relative_to(md_path(mode()), @root)}.")
  end

  defp run_mode(only) do
    corpus =
      @root
      |> Path.join("bench/corpus.exs")
      |> Code.eval_file()
      |> elem(0)
      |> Enum.filter(fn {name, _, _} -> only == [] or name in only end)

    rows = Enum.map(corpus, &measure/1)

    previous =
      case File.read(json_path(mode())) do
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
      json_path(mode()),
      Jason.encode!(%{"meta" => meta, "libraries" => rows}, pretty: true) <> "\n"
    )

    File.write!(md_path(mode()), markdown(meta, rows))

    IO.puts(
      "\nWrote #{Path.relative_to(md_path(mode()), @root)} and " <>
        "#{Path.relative_to(json_path(mode()), @root)}."
    )
  end

  defp measure({name, url, tag}) do
    dir = Path.join([@root, "tmp/corpus", name])

    work_dir =
      Path.join([
        @root,
        if(mode() == :beam, do: "tmp/corpus_work_v3", else: "tmp/corpus_work"),
        name
      ])

    IO.puts("== #{name} #{tag}")

    unless File.dir?(dir) do
      {_, 0} =
        System.cmd("git", ["clone", "-q", "--depth", "1", "--branch", tag, url, dir],
          stderr_to_stdout: true
        )
    end

    started = System.monotonic_time(:second)

    row =
      case ElixirTypeMigrator.migrate(dir, source: mode(), work_dir: work_dir) do
        {:ok, annotations, warnings} ->
          annotations
          |> counts()
          |> Map.merge(%{
            status: "ok",
            findings: Enum.count(warnings, &(&1.kind == :finding)),
            dynamic_bodies: Enum.count(warnings, &(&1.kind == :dynamic_body))
          })

        {:error, reason, _output} ->
          IO.puts("   check failed: #{reason}")

          # From source the translation still counts; from beams it needs a build.
          annotations = if mode() == :source, do: ElixirTypeMigrator.annotations(dir), else: []

          annotations
          |> counts()
          |> Map.merge(%{status: "error: " <> reason, findings: nil, dynamic_bodies: nil})
      end
      |> Map.merge(%{name: name, tag: tag})
      |> Map.put(:seconds, System.monotonic_time(:second) - started)

    IO.puts(
      "   #{inspect(Map.take(row, [:contracts, :gradual, :leaves, :findings, :dynamic_bodies]))}"
    )

    row
  end

  defp counts(annotations) do
    annotations
    |> ElixirTypeMigrator.gradual_share()
    |> Map.put(:skipped, Enum.count(annotations, & &1.skipped))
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
    {title, command, source} =
      if mode() == :beam,
        do: {"Baseline (v3: from beams)", "mix run bench/baseline.exs --source beam", "beam"},
        else: {"Baseline (v1)", "mix run bench/baseline.exs", "source"}

    header = """
    # #{title}

    `#{command}` over the libraries in `bench/corpus.exs`, specs and types read from
    #{source}. Translator #{meta["translator_version"]}, fork #{meta["fork"]}, run on
    #{meta["date"]}.

    - **Unresolved leaves**: type leaves the translation could not resolve, so gradual
      `dynamic()` in arguments and their upper bound in returns (v3's target: fewer). Leaves
      are counted after local types are expanded, so a contract over `Plug.Conn.t()` counts
      every field of the struct; **contracts with one** is the size-independent companion.
    - **Not placed**: contracts whose `@spec` covers only a shorter arity of a function with
      default arguments (the fork annotates the full arity only), or, from beams, specs
      generated by a macro, which have no `@spec` line to annotate; neither is checked.
    - **Findings**: contract violations; **dynamic bodies**: return mismatches whose body is
      inferred gradual and compatible with the contract (`dynamic()`, or `dynamic(X)` with X
      overlapping it), which the fork's strict return check rejects; a return disjoint from
      the contract is a finding.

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

    header <> Enum.join(lines ++ [totals], "\n") <> "\n" <> footer <> comparison(rows)
  end

  # From beams: each library against v1 (docs/baseline.json).
  defp comparison(rows) do
    with :beam <- mode(),
         {:ok, json} <- File.read(json_path(:source)) do
      v1 = json |> Jason.decode!() |> Map.fetch!("libraries") |> Map.new(&{&1["name"], &1})

      lines =
        for r <- rows, old = v1[r["name"]] do
          "| #{r["name"]} | #{pct(old["gradual_contracts"], old["contracts"])} → " <>
            "#{pct(r["gradual_contracts"], r["contracts"])} | " <>
            "#{pct(old["gradual"], old["leaves"])} → #{pct(r["gradual"], r["leaves"])} | " <>
            "#{old["findings"] || "—"} → #{r["findings"] || "—"} | " <>
            "#{old["dynamic_bodies"] || "—"} → #{r["dynamic_bodies"] || "—"} |"
        end

      sum = fn list, key -> list |> Enum.map(&(&1[key] || 0)) |> Enum.sum() end
      olds = Enum.flat_map(rows, &List.wrap(v1[&1["name"]]))

      total =
        "| **Total** | #{pct(sum.(olds, "gradual_contracts"), sum.(olds, "contracts"))} → " <>
          "#{pct(sum.(rows, "gradual_contracts"), sum.(rows, "contracts"))} | " <>
          "#{pct(sum.(olds, "gradual"), sum.(olds, "leaves"))} → " <>
          "#{pct(sum.(rows, "gradual"), sum.(rows, "leaves"))} | " <>
          "#{sum.(olds, "findings")} → #{sum.(rows, "findings")} | " <>
          "#{sum.(olds, "dynamic_bodies")} → #{sum.(rows, "dynamic_bodies")} |"

      """

      ## Compared with v1 (source)

      | Library | Contracts with an unresolved type | Unresolved leaves | Findings | Dynamic bodies |
      |---|--:|--:|--:|--:|
      #{Enum.join(lines ++ [total], "\n")}
      """
    else
      _ -> ""
    end
  end

  defp pct(_, 0), do: "0%"
  defp pct(n, total), do: "#{Float.round(100 * n / total, 1)}%"
end

Baseline.run(System.argv())
