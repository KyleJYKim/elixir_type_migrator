# Compares a corpus run (`mix type.migrate ... --results results.jsonl`) with the
# thesis dataset (results/dataset.jsonl of KyleJYKim/type_migrator), spec by spec.
#
#   mix run bench/compare_thesis.exs results.jsonl dataset.jsonl [PREFIX]
#
# PREFIX is what the run's project paths start with (default /corpus/). Specs are
# matched on file, module, function and arity. The thesis counted every warning
# about a function as a rejection, so a "dynamic" verdict is shown apart.

[results, dataset | rest] = System.argv()
prefix = List.first(rest) || "/corpus/"

read = fn path -> path |> File.stream!() |> Enum.map(&Jason.decode!/1) end
key = &{&1["file"], &1["module"], &1["function"], &1["arity"]}

runs =
  for r <- read.(results), do: Map.put(r, "name", String.replace_prefix(r["project"], prefix, ""))

{ok, failed} = Enum.split_with(runs, &(&1["status"] == "ok"))

now =
  for r <- ok, s <- r["specs"] || [], into: %{} do
    {key.(%{s | "file" => Path.join(r["name"], s["file"])}), s["verdict"]}
  end

names = MapSet.new(runs, & &1["name"])

# The run's project a dataset file belongs to: its longest matching directory.
project = fn file ->
  file
  |> Path.split()
  |> Enum.scan(&Path.join(&2, &1))
  |> Enum.reverse()
  |> Enum.find(&(&1 in names))
end

thesis =
  for e <- read.(dataset), name = project.(e["file"]), into: %{} do
    verdict =
      case e["typecheck"] do
        %{"analysis" => "success", "pass" => true} -> "pass"
        %{"analysis" => "success", "pass" => false} -> "fail"
        _ -> "no verdict"
      end

    {key.(e), {name, verdict}}
  end

built = MapSet.new(ok, & &1["name"])

pairs =
  for {k, {name, old}} <- thesis do
    {old, now[k] || if(name in built, do: "not matched", else: "not built")}
  end

columns = ["pass", "dynamic", "fail", "not_placed", "not matched", "not built"]
counts = Enum.frequencies(pairs)

IO.puts("Projects: #{length(ok)} checked, #{length(failed)} failed.")
IO.puts("Specs now: #{inspect(now |> Map.values() |> Enum.frequencies())}")

IO.puts(
  "Specs only in this run: #{Enum.count(now, fn {k, _} -> not is_map_key(thesis, k) end)}\n"
)

IO.puts("| Thesis \\ now | " <> Enum.join(columns, " | ") <> " | Total |")
IO.puts("|---|" <> String.duplicate("--:|", length(columns) + 1))

for old <- ["pass", "fail", "no verdict"] do
  row = Enum.map(columns, &Map.get(counts, {old, &1}, 0))
  IO.puts("| #{old} | " <> Enum.join(row, " | ") <> " | #{Enum.sum(row)} |")
end

IO.puts("\nFailed projects by dependency or reason:")

failed
|> Enum.frequencies_by(&(&1["dependency"] || &1["reason"]))
|> Enum.sort_by(fn {_, n} -> -n end)
|> Enum.each(fn {why, n} -> IO.puts("  #{n}  #{why}") end)
