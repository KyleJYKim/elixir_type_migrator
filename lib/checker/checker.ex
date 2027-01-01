defmodule ElixirTypeMigrator.Checker do
  @moduledoc """
  Checker layer: re-checks a project with its contracts in place.

  The project is mirrored into a work directory (its source is never
  modified), each annotation is inserted as `@assert_type_form …` above the
  `@spec` it translates, and the copy is compiled with the pinned
  `gldubc/elixir` fork. The type warnings it prints are parsed and their
  locations mapped back to the original files.

  The work directory keeps its `_build` between runs, so dependencies are
  compiled with the fork only once.
  """

  require Logger

  @typedoc """
  A translated contract to insert above the `@spec` at `line` of `file`. One
  with a `:skipped` reason is not inserted.
  """
  @type annotation :: %{
          required(:file) => Path.t(),
          required(:line) => pos_integer(),
          required(:form) => String.t(),
          optional(atom()) => term()
        }

  @typedoc "One type warning, located in the original (unannotated) source."
  @type warning :: %{
          file: Path.t(),
          line: pos_integer(),
          module: String.t(),
          function: String.t(),
          arity: non_neg_integer(),
          message: String.t(),
          kind: kind()
        }

  @typedoc """
  `:dynamic_body` marks a return mismatch where the body's inferred type is
  gradual and compatible with the contract: its static part fits the return
  and its dynamic part is not disjoint from it, e.g. `dynamic()` from a
  `GenServer.call` wrapper or `dynamic(%DateTime{})` against a precise
  `DateTime.t()`. The fork checks asserted returns with strict subtyping
  (3684a541), which such a body never satisfies; our fork patch
  (deploy/patches/0002) reports these as "only dynamically compatible". They
  come from that strict check, not from the body breaking its contract. A
  return disjoint from the contract, and everything else, is a `:finding`.
  """
  @type kind :: :finding | :dynamic_body

  @prefix "@assert_type_form "

  # Warnings are the result here, so a project that turns them into errors (in a
  # `compile` alias or in `elixirc_options`) is overruled.
  @compile_args ["compile", "--force", "--no-warnings-as-errors"]

  @doc """
  Checks `project_dir` with `annotations` (file paths relative to the project).

  Options:
    * `:elixir_bin` - the fork's `bin/` directory (default: `$TYPE_MIGRATOR_ELIXIR_BIN`)
    * `:work_dir` - where to mirror the project (default: under the system tmp dir)
    * `:mix_envs` - environments to try in order (default `["dev", "prod"]`); the
      next is tried when a compile fails, as dev/test-only deps often do not
      build with the fork
  """
  @spec check(Path.t(), [annotation()], keyword()) ::
          {:ok, [warning()]} | {:error, String.t(), String.t()}
  def check(project_dir, annotations, opts \\ []) do
    project_dir = Path.expand(project_dir)

    with {:ok, elixir_bin} <- elixir_bin(opts),
         work_dir = Keyword.get_lazy(opts, :work_dir, fn -> default_work_dir(project_dir) end),
         :ok <- mirror(project_dir, work_dir) do
      line_maps = annotate(work_dir, annotations)
      envs = Keyword.get(opts, :mix_envs, ["dev", "prod"])

      case compile(work_dir, elixir_bin, envs) do
        {:ok, output} -> {:ok, project_warnings(output, line_maps, work_dir)}
        {:error, reason, output} -> {:error, reason, output}
      end
    else
      {:error, reason} -> {:error, reason, ""}
    end
  end

  @typedoc """
  What a two-phase check hands the annotation function after compiling the
  project once without annotations: the mirrored project and the build.
  """
  @type build :: %{work_dir: Path.t(), env: String.t(), elixir_bin: Path.t()}

  @doc """
  Two-phase check, for annotations that come from compiled code (v3):
  compiles the mirrored project once without annotations, calls
  `annotations_fun` with the `t:build/0`, inserts what it returns and
  recompiles. Returns the annotations too, since they exist only after the
  first compile.

  Takes the options of `check/3`, plus `translate_only: true` to stop after
  the first compile and return the annotations without checking them.
  """
  @spec check_compiled(Path.t(), (build() -> [annotation()]), keyword()) ::
          {:ok, [annotation()], [warning()]} | {:error, String.t(), String.t()}
  def check_compiled(project_dir, annotations_fun, opts \\ []) do
    project_dir = Path.expand(project_dir)

    with {:ok, elixir_bin} <- elixir_bin(opts) do
      work_dir =
        opts
        |> Keyword.get_lazy(:work_dir, fn -> default_work_dir(project_dir) end)
        |> Path.expand()

      envs = Keyword.get(opts, :mix_envs, ["dev", "prod"])

      Enum.reduce_while(envs, {:error, "no MIX_ENV to try", ""}, fn env, _acc ->
        case two_phase(project_dir, work_dir, elixir_bin, env, annotations_fun, opts) do
          {:ok, _, _} = ok ->
            {:halt, ok}

          {:error, reason, output} = error ->
            Logger.debug("Compile failed in MIX_ENV=#{env}: #{reason}\n#{output}")
            {:cont, error}
        end
      end)
    else
      {:error, reason} -> {:error, reason, ""}
    end
  end

  defp two_phase(project_dir, work_dir, elixir_bin, env, annotations_fun, opts) do
    # Mirroring per env restores pristine sources, in case an earlier env's
    # attempt left annotations in them; _build survives.
    with :ok <- mirror_or_error(project_dir, work_dir),
         {:ok, _} <- compile_in(work_dir, elixir_bin, env) do
      annotations = annotations_fun.(%{work_dir: work_dir, env: env, elixir_bin: elixir_bin})

      if opts[:translate_only] do
        {:ok, annotations, []}
      else
        line_maps = annotate(work_dir, annotations)

        case mix(@compile_args, work_dir, elixir_bin, env, "mix compile") do
          {:ok, output} ->
            {:ok, annotations, project_warnings(output, line_maps, work_dir)}

          error ->
            error
        end
      end
    end
  end

  defp mirror_or_error(project_dir, work_dir) do
    case mirror(project_dir, work_dir) do
      :ok -> :ok
      {:error, reason} -> {:error, reason, ""}
    end
  end

  ## Annotating

  @doc """
  Inserts the annotations into the files under `root`. Returns, per file, a
  map from annotated line numbers back to the original ones.
  """
  @spec annotate(Path.t(), [annotation()]) :: %{Path.t() => %{pos_integer() => pos_integer()}}
  def annotate(root, annotations) do
    annotations
    |> Enum.reject(&Map.get(&1, :skipped))
    |> Enum.group_by(& &1.file)
    |> Map.new(fn {file, anns} ->
      path = Path.join(root, file)
      {source, line_map} = insert(File.read!(path), anns)
      File.write!(path, source)
      {file, line_map}
    end)
  end

  @doc false
  # Returns the annotated source and a map from its line numbers to the original ones.
  def insert(source, annotations) do
    by_line = Map.new(annotations, &{&1.line, &1.form})

    {lines, line_map, _} =
      source
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.reduce({[], %{}, 0}, fn {line, orig}, {acc, map, shift} ->
        case by_line do
          %{^orig => form} ->
            indent = line |> String.split(~r/\S/, parts: 2) |> hd()
            ann = indent <> @prefix <> String.replace(form, "\n", " ")
            # The annotation line maps to the spec it translates.
            map = map |> Map.put(orig + shift, orig) |> Map.put(orig + shift + 1, orig)
            {[line, ann | acc], map, shift + 1}

          _ ->
            {[line | acc], Map.put(map, orig + shift, orig), shift}
        end
      end)

    {lines |> Enum.reverse() |> Enum.join("\n"), line_map}
  end

  # Maps the warning's location, and every `file:line` the message cites,
  # from the annotated copy back to the original source.
  defp unmap(warning, line_maps) do
    line = remap(line_maps, warning.file, warning.line)

    message =
      Enum.reduce(line_maps, warning.message, fn {file, map}, message ->
        Regex.replace(~r/(?<=^|\s)#{Regex.escape(file)}:(\d+)/, message, fn _, n ->
          "#{file}:#{Map.get(map, String.to_integer(n), n)}"
        end)
      end)

    %{warning | line: line, message: message}
  end

  # Only warnings in the project's own files: a fresh work dir also compiles
  # the dependencies, and the fork reports type warnings in their code too,
  # which no contract of the project caused.
  defp project_warnings(output, line_maps, work_dir) do
    output
    |> qualify_umbrella_files(work_dir)
    |> parse_warnings()
    |> Enum.filter(&own_file?(&1.file, work_dir))
    |> Enum.map(&unmap(&1, line_maps))
  end

  # In an umbrella each app is compiled from its own directory, so the compiler
  # names files relative to the app ("lib/one.ex"), below a "==> one" header.
  # Rewrites them relative to the project ("apps/one/lib/one.ex").
  defp qualify_umbrella_files(output, work_dir) do
    with {:ok, mix_exs} <- File.read(Path.join(work_dir, "mix.exs")),
         [_, apps_path] <- Regex.run(~r/^[^#\n]*\bapps_path:\s*"([^"]+)"/m, mix_exs) do
      ~r/^==> (\S+)$/m
      |> Regex.split(output, include_captures: true)
      |> Enum.map_reduce(nil, fn
        # Mix requires an app's directory to have the app's name.
        "==> " <> app = header, _dir -> {header, Path.join(apps_path, app)}
        text, nil -> {text, nil}
        text, dir -> {qualify(text, dir, work_dir), dir}
      end)
      |> elem(0)
      |> Enum.join()
    else
      _ -> output
    end
  end

  defp qualify(text, dir, work_dir) do
    Regex.replace(~r/(?<=\s)([^\s:]+\.\w+)(?=:\d+)/, text, fn _, file ->
      path = Path.join(dir, file)
      if File.regular?(Path.join(work_dir, path)), do: path, else: file
    end)
  end

  defp own_file?(file, work_dir) do
    Path.type(file) == :relative and not String.starts_with?(file, "deps/") and
      File.regular?(Path.join(work_dir, file))
  end

  defp remap(line_maps, file, line) do
    line_maps |> Map.get(file, %{}) |> Map.get(line, line)
  end

  ## Compiling

  defp compile(work_dir, elixir_bin, envs) do
    Enum.reduce_while(envs, {:error, "no MIX_ENV to try", ""}, fn env, _acc ->
      case compile_in(work_dir, elixir_bin, env) do
        {:ok, output} ->
          {:halt, {:ok, output}}

        {:error, reason, output} = error ->
          Logger.debug("Compile failed in MIX_ENV=#{env}: #{reason}\n#{output}")
          {:cont, error}
      end
    end)
  end

  defp compile_in(work_dir, elixir_bin, env) do
    with {:ok, _} <- mix(["deps.get"], work_dir, elixir_bin, env, "mix deps.get") do
      patch_certifi(work_dir)

      # --force recompiles the project's own modules, where the annotations live,
      # so the checker re-emits its warnings even when _build is up to date.
      mix(@compile_args, work_dir, elixir_bin, env, "mix compile")
    end
  end

  @certifi_pem ~S|filename:join([AppDir, "certs_spec", "cacerts.pem"])|

  @doc false
  # certifi 2.0.0 (pinned by hackney 1.9.0) lists certs_spec in extra_src_dirs.
  # rebar3 3.28 recreates that directory empty in _build, where certifi's parse
  # transform looks for cacerts.pem, so it cannot compile. Point it at the file
  # in deps/ instead. Only the mirror is patched: never through a symlink, which
  # could lead back to the project.
  def patch_certifi(work_dir) do
    dir = Path.join([Path.expand(work_dir), "deps", "certifi"])
    transform = Path.join(dir, "src/certifi_pt.erl")
    pem = Path.join(dir, "certs_spec/cacerts.pem")

    with true <- File.regular?(pem),
         false <-
           Enum.any?([Path.dirname(dir), dir, Path.dirname(transform), transform], &symlink?/1),
         {:ok, config} <- File.read(Path.join(dir, "rebar.config")),
         true <- config =~ ~r/extra_src_dirs\s*,\s*\[\s*"certs_spec"/,
         {:ok, source} <- File.read(transform),
         true <- String.contains?(source, @certifi_pem) do
      # `_ = AppDir` keeps the variable used.
      path = :io_lib.format("~tp", [String.to_charlist(pem)]) |> to_string()
      patched = String.replace(source, @certifi_pem, "_ = AppDir,\n  #{path}")
      File.write!(transform, patched)
      Logger.info("Patched certifi in the work dir to read #{pem}")
      :patched
    else
      _ -> :unchanged
    end
  end

  defp symlink?(path), do: match?({:ok, _}, File.read_link(path))

  defp mix(args, work_dir, elixir_bin, env, label) do
    {output, status} =
      System.cmd(Path.join(elixir_bin, "mix"), args,
        cd: work_dir,
        env: env_vars(elixir_bin, env),
        stderr_to_stdout: true
      )

    # A project can force colours (`config :elixir, ansi_enabled: true`), which
    # would hide the "warning:" headers from parse_warnings/1.
    output = String.replace(output, ~r/\e\[[0-9;]*m/, "")

    cond do
      status != 0 -> {:error, "#{label} exited with status #{status} (MIX_ENV=#{env})", output}
      output =~ ~r/\*\* \(\w*Error\)/ -> {:error, "#{label} raised (MIX_ENV=#{env})", output}
      true -> {:ok, output}
    end
  end

  defp env_vars(elixir_bin, env) do
    path = {"PATH", elixir_bin <> ":" <> System.get_env("PATH", "")}
    vars = [{"MIX_ENV", env}, path]

    # A project's .tool-versions may pin an OTP that is not installed, which makes
    # asdf's `erl` shim fail; the fork only needs the OTP it was built with.
    case System.get_env("ASDF_ERLANG_VERSION") || asdf_erlang_version() do
      nil -> vars
      version -> [{"ASDF_ERLANG_VERSION", version} | vars]
    end
  end

  defp asdf_erlang_version do
    case File.ls(Path.expand("~/.asdf/installs/erlang")) do
      {:ok, [_ | _] = versions} -> Enum.max_by(versions, &version_key/1)
      _ -> nil
    end
  end

  defp version_key(version) do
    version
    |> String.split(".")
    |> Enum.map(fn part ->
      case Integer.parse(part) do
        {n, _} -> n
        :error -> -1
      end
    end)
  end

  ## Work directory

  defp elixir_bin(opts) do
    case Keyword.get(opts, :elixir_bin) || System.get_env("TYPE_MIGRATOR_ELIXIR_BIN") do
      nil ->
        {:error, "no fork given: pass :elixir_bin or set TYPE_MIGRATOR_ELIXIR_BIN"}

      bin ->
        bin = Path.expand(bin)

        if File.exists?(Path.join(bin, "mix")),
          do: {:ok, bin},
          else: {:error, "no mix in #{bin}"}
    end
  end

  @doc "Where `project_dir` is mirrored when no `:work_dir` is given."
  @spec default_work_dir(Path.t()) :: Path.t()
  def default_work_dir(project_dir) do
    project_dir = Path.expand(project_dir)
    hash = project_dir |> :erlang.phash2() |> Integer.to_string(16)

    Path.join([
      System.tmp_dir!(),
      "elixir_type_migrator",
      Path.basename(project_dir) <> "-" <> hash
    ])
  end

  # rsync keeps the work dir's _build (excluded paths survive --delete) and
  # refreshes the sources, so earlier annotations are always replaced.
  defp mirror(project_dir, work_dir) do
    File.mkdir_p!(work_dir)

    args =
      ~w(-a --delete --exclude /_build --exclude /.git --exclude /.elixir_ls) ++
        [project_dir <> "/", work_dir <> "/"]

    case System.cmd("rsync", args, stderr_to_stdout: true) do
      {_, 0} -> :ok
      {output, status} -> {:error, "rsync exited with status #{status}: #{output}"}
    end
  rescue
    e in ErlangError -> {:error, "rsync not available: #{Exception.message(e)}"}
  end

  ## Warnings

  @doc """
  Parses the type warnings out of compiler output. Other compiler warnings
  (deprecations, unused variables, …) are dropped.
  """
  @spec parse_warnings(String.t()) :: [warning()]
  def parse_warnings(output) do
    output
    # The compiler indents most warning headers, so allow leading whitespace.
    |> String.split(~r/\n(?=[ \t]*warning:)/)
    |> Enum.flat_map(&parse_warning/1)
  end

  # `file:line:col: Mod.fun/arity`; the column is optional and the file may carry
  # an "(app version) " prefix for dependency code. The file capture is lazy so it
  # never swallows the line number.
  @location ~r/└─\s+(?:\([^)]*\)\s+)?(.+?):(\d+)(?::\d+)?:\s+([\w.]+)\.([^.\/\s]+)\/(\d+)/

  defp parse_warning(block) do
    with true <- String.contains?(block, "type warning found at:"),
         [_, file, line, module, function, arity] <- Regex.run(@location, block) do
      message =
        block
        |> String.split("type warning found at:")
        |> hd()
        |> String.trim()
        |> String.replace(~r/^warning:\s*/, "")
        |> dedent()

      [
        %{
          file: file,
          line: String.to_integer(line),
          module: module,
          function: function,
          arity: String.to_integer(arity),
          message: message,
          kind: kind(message)
        }
      ]
    else
      _ -> []
    end
  end

  # The fork patch tells gradual-but-compatible returns apart (see kind/0).
  defp kind("asserted return type is only dynamically compatible" <> _), do: :dynamic_body

  # A fork without that patch: only a bare dynamic() body is known compatible.
  defp kind(message) do
    inferred =
      Regex.run(
        ~r/the inferred return type is:\s*\n(.*?)\n\s*but @assert_type expects:/s,
        message,
        capture: :all_but_first
      )

    if String.starts_with?(message, "asserted return type does not match") and
         match?([type] when is_binary(type), inferred) and
         String.trim(hd(inferred)) == "dynamic()",
       do: :dynamic_body,
       else: :finding
  end

  defp dedent(text) do
    lines = String.split(text, "\n")

    indent =
      lines
      |> Enum.drop(1)
      |> Enum.reject(&(String.trim(&1) == ""))
      |> Enum.map(fn line -> byte_size(line) - byte_size(String.trim_leading(line)) end)
      |> Enum.min(fn -> 0 end)

    [first | rest] = lines

    Enum.map_join([first | Enum.map(rest, &trim_indent(&1, indent))], "\n", & &1)
  end

  defp trim_indent(line, n) do
    case line do
      <<pad::binary-size(^n), rest::binary>> -> if String.trim(pad) == "", do: rest, else: line
      _ -> String.trim_leading(line)
    end
  end
end
