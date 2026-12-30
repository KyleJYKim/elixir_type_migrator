defmodule Mix.Tasks.Type.Migrate do
  @shortdoc "Translates a project's TypeSpecs to Elixir Types and checks the code against them"

  @moduledoc """
  Translates every `@spec` in a project into an Elixir Type and re-checks the
  project with the `gldubc/elixir` fork, contracts in place. Each type warning
  is listed with its function, the contract and the value that breaks it.

      mix type.migrate [PROJECT_DIR] [options]

  `PROJECT_DIR` defaults to the current directory. The project's source is
  never modified unless `--write` is given.

  ## Options

    * `--elixir-bin DIR` - the fork's `bin/` directory
      (default: `$TYPE_MIGRATOR_ELIXIR_BIN`)
    * `--work-dir DIR` - where to mirror the project for checking
      (default: a directory under the system tmp dir, reused between runs)
    * `--env ENV` - the only `MIX_ENV` to compile in (default: try `dev`, then `prod`)
    * `--write` - also insert the `@assert_type_form` annotations into the
      project's files, for review; files that already have any are skipped
    * `--translate-only` - list the translations without checking them
    * `--source beam|source` - where specs and types come from (default `beam`):
      `beam` (v3) compiles the project once with the fork and reads its `.beam`
      files, so types from dependencies, Elixir and OTP resolve; `source` (v1)
      reads the project's `.ex` files. With `beam`, `--translate-only` still
      compiles, so it needs the fork; `--source source --translate-only` does not.
  """

  use Mix.Task

  alias ElixirTypeMigrator.Checker

  @switches [
    elixir_bin: :string,
    work_dir: :string,
    env: :string,
    write: :boolean,
    translate_only: :boolean,
    source: :string
  ]

  @impl Mix.Task
  def run(argv) do
    {opts, args} = OptionParser.parse!(argv, strict: @switches)

    project_dir =
      case args do
        [] -> File.cwd!()
        [dir] -> dir
        _ -> Mix.raise("Expected at most one PROJECT_DIR, got: #{Enum.join(args, " ")}")
      end
      |> Path.expand()

    unless File.regular?(Path.join(project_dir, "mix.exs")) do
      Mix.raise("No mix.exs in #{project_dir}")
    end

    annotations =
      case opts[:source] || "beam" do
        "source" -> run_from_source(project_dir, opts)
        "beam" -> run_from_beams(project_dir, opts)
        other -> Mix.raise("--source must be beam or source, got: #{other}")
      end

    if opts[:write], do: write(project_dir, annotations)
  end

  defp run_from_source(project_dir, opts) do
    Mix.shell().info("Translating specs in #{project_dir} ...")
    annotations = ElixirTypeMigrator.annotations(project_dir)
    summary(annotations)

    if opts[:translate_only] do
      Enum.each(annotations, &print_translation/1)
    else
      check(project_dir, annotations, opts)
    end

    annotations
  end

  defp run_from_beams(project_dir, opts) do
    Mix.shell().info(
      "Compiling #{project_dir} with the fork, then reading its typespecs from the beams" <>
        " (the first run also compiles its deps) ..."
    )

    check_opts = [{:translate_only, opts[:translate_only] || false} | check_opts(opts)]

    case Checker.check_compiled(project_dir, &ElixirTypeMigrator.beam_annotations/1, check_opts) do
      {:ok, annotations, warnings} ->
        summary(annotations)

        if opts[:translate_only],
          do: Enum.each(annotations, &print_translation/1),
          else: report(warnings, annotations)

        annotations

      {:error, reason, output} ->
        if output != "", do: Mix.shell().error(output)
        Mix.raise("Could not check #{project_dir}: #{reason}")
    end
  end

  defp summary(annotations) do
    files = annotations |> Enum.map(& &1.file) |> Enum.uniq() |> length()
    Mix.shell().info("Translated #{length(annotations)} specs in #{files} files.")
    Mix.shell().info(gradual_line(annotations))

    skipped = Enum.filter(annotations, & &1[:skipped])

    if skipped != [] do
      Mix.shell().info("Not placed (#{length(skipped)}):")

      Enum.each(skipped, fn a ->
        Mix.shell().info("  #{a.module}.#{a.function}  #{a.file}:#{a.line}  #{a.skipped}")
      end)
    end
  end

  defp check_opts(opts) do
    [elixir_bin: opts[:elixir_bin], work_dir: opts[:work_dir]]
    |> Keyword.reject(fn {_, v} -> is_nil(v) end)
    |> then(fn o -> if env = opts[:env], do: [{:mix_envs, [env]} | o], else: o end)
  end

  defp check(project_dir, annotations, opts) do
    check_opts = check_opts(opts)

    Mix.shell().info("Checking with the fork (the first run also compiles its deps) ...")

    case Checker.check(project_dir, annotations, check_opts) do
      {:ok, warnings} ->
        report(warnings, annotations)

      {:error, reason, output} ->
        if output != "", do: Mix.shell().error(output)
        Mix.raise("Could not check #{project_dir}: #{reason}")
    end
  end

  defp report(warnings, annotations) do
    contracts = Enum.group_by(annotations, &{&1.module, &1.function})

    {findings, dynamic} =
      warnings
      |> Enum.sort_by(&{&1.file, &1.line})
      |> Enum.split_with(&(&1.kind == :finding))

    findings
    |> Enum.map(&{&1, Map.get(contracts, {&1.module, &1.function}, [])})
    |> Enum.each(&print_warning/1)

    if dynamic != [] do
      Mix.shell().info([
        "\n",
        :bright,
        "Dynamic bodies",
        :reset,
        " (the body's inferred return type is gradual and compatible with the contract," <>
          " dynamic() or dynamic(X) with X overlapping it; the fork's strict return check" <>
          " rejects it):"
      ])

      Enum.each(dynamic, fn w ->
        Mix.shell().info("  #{w.module}.#{w.function}/#{w.arity}  #{w.file}:#{w.line}")
      end)
    end

    Mix.shell().info("\n#{length(findings)} findings, #{length(dynamic)} dynamic bodies.")
  end

  defp print_warning({w, contracts}) do
    Mix.shell().info([
      "\n",
      :bright,
      "#{w.module}.#{w.function}/#{w.arity}",
      :reset,
      "  #{w.file}:#{w.line}"
    ])

    Enum.each(contracts, fn c ->
      Mix.shell().info(["  contract: ", :cyan, "@assert_type_form #{c.form}", :reset])
    end)

    w.message
    |> String.split("\n")
    |> Enum.each(&Mix.shell().info("  " <> &1))
  end

  defp gradual_line(annotations) do
    share = ElixirTypeMigrator.gradual_share(annotations)

    "Unresolved (gradual dynamic()): #{share.gradual} of #{share.leaves} type leaves " <>
      "(#{percent(share.gradual, share.leaves)}), in #{share.gradual_contracts} of " <>
      "#{share.contracts} contracts (#{percent(share.gradual_contracts, share.contracts)})."
  end

  defp percent(_, 0), do: "0%"
  defp percent(n, total), do: "#{Float.round(100 * n / total, 1)}%"

  defp print_translation(a) do
    Mix.shell().info("#{a.file}:#{a.line}  #{a.module}.#{a.function}  #{a.form}")
  end

  defp write(project_dir, annotations) do
    {skip, todo} =
      annotations
      |> Enum.group_by(& &1.file)
      |> Enum.split_with(fn {file, _} ->
        File.read!(Path.join(project_dir, file)) =~ "@assert_type_form"
      end)

    Enum.each(skip, fn {file, _} ->
      Mix.shell().info("Skipped #{file}: it already has @assert_type_form annotations.")
    end)

    Checker.annotate(project_dir, Enum.flat_map(todo, &elem(&1, 1)))
    Mix.shell().info("Wrote annotations into #{length(todo)} files under #{project_dir}.")
  end
end
