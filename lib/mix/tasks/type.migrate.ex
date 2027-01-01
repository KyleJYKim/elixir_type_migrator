defmodule Mix.Tasks.Type.Migrate do
  @shortdoc "Translates a project's TypeSpecs to Elixir Types and checks the code against them"

  @moduledoc """
  Translates every `@spec` in a project into an Elixir Type and re-checks the
  project with the `gldubc/elixir` fork, contracts in place. Each type warning
  is listed with its function, the contract and the value that breaks it.

      mix type.migrate [PROJECT_DIR ...] [options]

  `PROJECT_DIR` defaults to the current directory. The project's source is
  never modified unless `--write` is given.

  With several projects, or with `--results`, a project that fails (usually
  because it or a dependency does not build with the fork) is recorded and the
  run goes on to the next one.

  ## Options

    * `--elixir-bin DIR` - the fork's `bin/` directory
      (default: `$TYPE_MIGRATOR_ELIXIR_BIN`)
    * `--work-dir DIR` - where to mirror the project for checking
      (default: a directory under the system tmp dir, reused between runs);
      only with a single project
    * `--keep-work-dirs` - with several projects or `--results`, each project's
      default work directory is deleted once the project is done, so a long run
      does not fill the disk; this keeps them. A `--work-dir` is never deleted
    * `--env ENV` - the only `MIX_ENV` to compile in (default: try `dev`, then `prod`)
    * `--write` - also insert the `@assert_type_form` annotations into the
      project's files, for review; files that already have any are skipped
    * `--translate-only` - list the translations without checking them
    * `--source beam|source` - where specs and types come from (default `beam`):
      `beam` (v3) compiles the project once with the fork and reads its `.beam`
      files, so types from dependencies, Elixir and OTP resolve; `source` (v1)
      reads the project's `.ex` files. With `beam`, `--translate-only` still
      compiles, so it needs the fork; `--source source --translate-only` does not.
    * `--results FILE` - append one JSON object per project to `FILE` as soon as
      it is done: `project`, `status` (`"ok"` or `"error"`), `seconds`, and either
      the counts (`contracts`, `skipped`, `findings`, `dynamic_bodies`) and
      `specs`, the verdict on each function with a `@spec`
      (`ElixirTypeMigrator.verdicts/2`; `null` with `--translate-only`), or the
      `reason`, the `dependency` that did not compile (or `null`) and the end of
      the build's `output`. Failures are then data, so the exit status is 0;
      without `--results` it is 1 if any project failed.
  """

  use Mix.Task

  alias ElixirTypeMigrator.Checker

  @switches [
    elixir_bin: :string,
    work_dir: :string,
    env: :string,
    write: :boolean,
    translate_only: :boolean,
    source: :string,
    results: :string,
    keep_work_dirs: :boolean
  ]

  # How much of a failed build's output a --results record keeps.
  @output_lines 40

  @impl Mix.Task
  def run(argv) do
    {opts, args} = OptionParser.parse!(argv, strict: @switches)

    dirs = if args == [], do: [File.cwd!()], else: Enum.map(args, &Path.expand/1)

    if (opts[:source] || "beam") not in ["beam", "source"] do
      Mix.raise("--source must be beam or source, got: #{opts[:source]}")
    end

    if opts[:work_dir] && length(dirs) > 1 do
      Mix.raise("--work-dir takes a single PROJECT_DIR, got #{length(dirs)}")
    end

    case {dirs, opts[:results]} do
      {[dir], nil} -> run_one(dir, opts)
      {dirs, results} -> run_all(dirs, results, opts)
    end
  end

  defp run_one(project_dir, opts) do
    case migrate(project_dir, opts) do
      {:ok, _, _} ->
        :ok

      {:error, reason, output} ->
        if output != "", do: Mix.shell().error(output)
        Mix.raise(failure(project_dir, reason))
    end
  end

  defp run_all(dirs, results, opts) do
    # Fail on an unwritable file now, not after the first project's build.
    if results do
      File.mkdir_p!(Path.dirname(results))
      File.write!(results, "", [:append])
    end

    failed =
      Enum.filter(dirs, fn dir ->
        started = System.monotonic_time(:second)
        result = migrate_safely(dir, opts)
        seconds = System.monotonic_time(:second) - started

        if results do
          line = dir |> record(result, seconds) |> Jason.encode!()
          File.write!(results, line <> "\n", [:append])
        end

        unless opts[:work_dir] || opts[:keep_work_dirs], do: delete_work_dir(dir)

        with {:error, reason, output} <- result do
          Mix.shell().error(last_lines(output))
          Mix.shell().error(failure(dir, reason) <> "\n")
        end

        match?({:error, _, _}, result)
      end)

    Mix.shell().info("#{length(dirs) - length(failed)} of #{length(dirs)} projects checked.")

    if failed != [] do
      message = "Failed:\n" <> Enum.map_join(failed, "\n", &"  #{&1}")
      if results, do: Mix.shell().info(message), else: Mix.raise(message)
    end
  end

  # A leftover copy only costs disk space, so it does not fail the project.
  defp delete_work_dir(project_dir) do
    with {:error, reason, path} <- File.rm_rf(Checker.default_work_dir(project_dir)) do
      Mix.shell().error("Could not delete #{path}: #{:file.format_error(reason)}")
    end
  end

  # One project's crash must not end the run either.
  defp migrate_safely(project_dir, opts) do
    migrate(project_dir, opts)
  catch
    kind, reason ->
      {:error, "crashed: " <> Exception.format_banner(kind, reason, __STACKTRACE__),
       Exception.format(kind, reason, __STACKTRACE__)}
  end

  defp failure(project_dir, reason), do: "Could not check #{project_dir}: #{reason}"

  defp record(project_dir, {:ok, annotations, warnings}, seconds) do
    count = fn kind -> warnings && Enum.count(warnings, &(&1.kind == kind)) end

    %{
      project: project_dir,
      status: "ok",
      seconds: seconds,
      contracts: length(annotations),
      skipped: Enum.count(annotations, & &1[:skipped]),
      findings: count.(:finding),
      dynamic_bodies: count.(:dynamic_body),
      specs: warnings && ElixirTypeMigrator.verdicts(annotations, warnings)
    }
  end

  defp record(project_dir, {:error, reason, output}, seconds) do
    dependency =
      case Regex.run(~r/could not compile dependency :(\w+)/i, output) do
        [_, name] -> name
        nil -> nil
      end

    %{
      project: project_dir,
      status: "error",
      seconds: seconds,
      reason: String.replace_invalid(reason),
      dependency: dependency,
      output: output |> last_lines() |> String.replace_invalid()
    }
  end

  defp last_lines(output) do
    output
    |> String.trim_trailing()
    |> String.split("\n")
    |> Enum.take(-@output_lines)
    |> Enum.join("\n")
  end

  # The warnings are nil when nothing was checked (--translate-only).
  defp migrate(project_dir, opts) do
    result =
      cond do
        not File.regular?(Path.join(project_dir, "mix.exs")) ->
          {:error, "No mix.exs in #{project_dir}", ""}

        opts[:source] == "source" ->
          run_from_source(project_dir, opts)

        true ->
          run_from_beams(project_dir, opts)
      end

    with {:ok, annotations, _} <- result do
      if opts[:write], do: write(project_dir, annotations)
      result
    end
  end

  defp run_from_source(project_dir, opts) do
    Mix.shell().info("Translating specs in #{project_dir} ...")
    annotations = ElixirTypeMigrator.annotations(project_dir)
    summary(annotations)

    if opts[:translate_only] do
      Enum.each(annotations, &print_translation/1)
      {:ok, annotations, nil}
    else
      check(project_dir, annotations, opts)
    end
  end

  defp run_from_beams(project_dir, opts) do
    Mix.shell().info(
      "Compiling #{project_dir} with the fork, then reading its typespecs from the beams" <>
        " (the first run also compiles its deps) ..."
    )

    check_opts = [{:translate_only, opts[:translate_only] || false} | check_opts(opts)]

    with {:ok, annotations, warnings} <-
           Checker.check_compiled(project_dir, &ElixirTypeMigrator.beam_annotations/1, check_opts) do
      summary(annotations)

      if opts[:translate_only] do
        Enum.each(annotations, &print_translation/1)
        {:ok, annotations, nil}
      else
        report(warnings, annotations)
        {:ok, annotations, warnings}
      end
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

    with {:ok, warnings} <- Checker.check(project_dir, annotations, check_opts) do
      report(warnings, annotations)
      {:ok, annotations, warnings}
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
