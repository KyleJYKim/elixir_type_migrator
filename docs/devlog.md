# Devlog

## 2026-11-09 (Mon)
- Created the repo and wrote the one-page spec (docs/SPEC.md).
- Open: confirm checkpoints, GPU access, dataset and type_migrator status (SPEC §5).

## 2026-12-03 (Thu)
- Scaffolded the mix project and ported the translator from `type_migrator` into the SPEC §2 layers:
  Source, TypeTable, Translator, Emitter. The 41 thesis tests pass unchanged, plus 3 new Source tests.
- Moved all file reading into `Source`; Translator now takes ASTs (no I/O).
- The translator runs on stock Elixir 1.20.5; only the Checker needs the fork.
- Checker: mirrors the project into a work dir, inserts `@assert_type_form` above each `@spec`,
  compiles with the fork (dev, then prod), parses type warnings and maps lines back to the source.
  `ElixirTypeMigrator.migrate/2` runs the whole pipeline; 49 tests pass (1 needs the fork).
- Found: the fork checks asserted returns with strict `subtype?` (gldubc 3684a541), so a `dynamic()`
  return rejects every body. Unresolved return types (e.g. `String.t()`) give false positives.
- Decided (option 1): unresolved types stay `dynamic()` in arguments and become their upper bound in
  returns (`term()`, or `t` for `dynamic(t)`); function-type arguments flip the position. SPEC §1 updated.
  The demo's `String.t()` false positive is gone; 53 tests pass.
- `mix type.migrate`: lists each warning with function, location, contract and message;
  `--translate-only`, `--write`, `--env`, `--work-dir`. 56 tests pass.
- Ran it on gen_stage @ 6591314 (25 specs, 2 files): 12 warnings, none a real bug:
  - 9: body calls an untyped function (GenServer.call), inferred `dynamic()`, which strict
    return subtyping rejects against any precise return.
  - 2: the callee `call/3` is specced `:: term` and translated exactly, so wrappers with a
    narrower spec warn (the BACKLOG `:: term` question).
  - 1: `ConsumerSupervisor.start_link/2`, whose two arity-2 specs become one intersection
    annotation, which the default-argument clause of start_link/3 does not satisfy. The
    intersection is intended: the translation turns multi-clause specs into one annotation.
- Report now separates "unchecked bodies" (return mismatch, inferred return exactly `dynamic()`)
  from findings. gen_stage: 3 findings (2 `:: term`, 1 start_link/2 intersection), 9 unchecked bodies.
  57 tests pass.
- Service (`lib/service/`, Plug + Bandit): `POST /migrate` per SPEC §2 (translation, unresolved
  references, latency), `GET /health`, 400s with JSON errors, per-item 2 s timeout. Starts only
  with `TYPE_MIGRATOR_SERVE=true`. Verified with curl locally.
- Fork commit 6c6ab0e is on no remote, so the arity fix is vendored as
  `deploy/patches/0001-…patch` on top of gldubc 3684a541e (verified to reproduce 6c6ab0e).
- Dockerfile (fork stage → build → slim runtime), docker-compose.yml, GitHub Actions CI (tests on
  stock Elixir + fork with a cached fork build; Docker build + /migrate and type.migrate smoke tests).
  Docker is not installed locally: the image is verified only by CI, after the first push.
- 65 tests pass (63 without the fork).

## 2026-12-04 (Fri)
- Settled: multi-clause specs → one intersection annotation is the intended translation, so the
  start_link/2 finding is not a translator bug. Standard types (`String.t()`, …) stay unresolved in
  v1; resolving them needs cached stdlib data, which v3's `.beam` reading replaces.
- Docker image verified locally (health, /migrate, type.migrate on the demo); CI green on first
  push. PR #1 (v1 port) merged.

## 2026-12-06 (Sun)
- Atom safety for `/migrate` (PR #2): unknown names parse as a bounded placeholder pool and are
  restored in the output; 503 above 90% of the atom table. Rate limiting is still open.
- Tagged **v1.0.0**. 70 tests pass (68 without the fork).
- Per-IP rate limit for `/migrate` (PR #3): 30 requests per 60 s window, 429 with retry-after.
- Deployed to Fly.io: https://elixir-type-migrator.fly.dev (one auto-stopping machine,
  `fly deploy --ha=false`). Live checks: /health, /migrate, and the 31st request → 429. Done
  criterion 5 (public demo) met.
- Settled: a hand-written `term` / `term()` translates to exact `term()`, as the thesis
  translator always has; not a question for Duboc. The gen_stage `estimate_buffered_count/2` and
  `sync_info/3` warnings (narrower spec over a `call/3 :: term` wrapper) are findings.
- Renamed "unchecked bodies" to "dynamic bodies" (`:dynamic_body`). `dynamic()` is gradual and
  still checked; those warnings come from the fork's strict `subtype?` return check, not from
  bodies that cannot be checked. Docs no longer call unresolved types "unchecked".
- Web UI at `GET /` (priv/static, no external assets, strict CSP): paste a spec, get the
  highlighted `@assert_type_form`, copy it, see unresolved types; examples; handles 429.
- Baseline (`bench/baseline.exs`, `docs/baseline.md`): 10 pinned libraries, 607 contracts,
  15.5% of type leaves unresolved, 87.8% of contracts with at least one; 205 findings, 177
  dynamic bodies. `mix type.migrate` now prints the unresolved share.
- Fixed: a `@spec` for only a shorter arity of a default-argument function (flow `run/1`, mint
  `decode_next/1`) was placed above the full-arity `def`, and the fork crashed. Such contracts
  are now reported as "not placed" (44 in the corpus); mint and flow now check.

## v3: types from compiled code
- Step 1, `ElixirTypeMigrator.Source.Beam`: reads `@type`s and `@spec`s from `.beam` debug info
  (`Code.Typespec`), wraps each module in a synthetic module AST in the source parser's shape
  (module atoms → `__aliases__`, `{:{}, _, [a, b]}` → `{a, b}`), keeps spec lines and the source
  file. Translator and Emitter unchanged.
- Spike on gen_stage, with the type table from gen_stage + Elixir + OTP beams: contracts with an
  unresolved type 15 → 2 of 25, unresolved leaves 7.1% → 1.2%; `GenServer.on_start`,
  `Enumerable.t`, `GenStage.stage` now resolve. Reading 491 beams + table: < 2 s.
- Next: two-phase check (compile clean → read beams → annotate → recompile), `--source beam`,
  rerun the baseline.
- Step 2 (2026-12-23), `migrate(dir, source: :beam)` / `mix type.migrate --source beam`:
  `Checker.check_compiled` compiles the project once with the fork, reads its beams plus the
  closure of types they refer to (deps, Elixir, OTP), annotates, recompiles. Warnings from
  dependencies are excluded (5 of the first v1 baseline's 205 findings came from deps).
  `bench/baseline.exs --source beam` writes `docs/baseline-v3.*`, compared with v1.
- `bench/unresolved.exs` (2026-12-28): labels every gradual leaf, v1 and v3 (remote, local,
  struct without fields, recursive or var, Erlang record, ...), via
  `Emitter.process(:gradual_leaves, ...)` on the same pipeline as the annotations.
- Fixed (2026-12-30): the recursion check compared type names only, so a same-named type in
  another module (`B.t` inside `A.t`) counted as recursion, and the cycle `B.s → C.r → B.s`
  hung. It now compares `{module, name, arity}`. v3 gradual leaves 6238 → 4306.
- Translated: `iodata()`, negative integer literals (`-1`), Erlang `string()` (charlist) and
  `record(:name)` (`dynamic(tuple())` in arguments, `tuple()` in returns; the fork has no
  record forms).
- Fork patch `0002`: a return that is not a subtype of the contract but is gradual and
  compatible with it (`dynamic(X)`, X overlapping the contract) is reported as "only
  dynamically compatible", counted as a dynamic body; disjoint returns stay findings.
- Fixed: `when` constraints that refer to other constraints (`Flow.Window.trigger`'s
  `trigger_fun → trigger_fun_return → acc`) were left as unknown local types, and a constraint
  inside a tuple, list or function argument was never substituted. Constraint definitions are
  now resolved transitively (a constraint reaching itself stays `dynamic()`).
- Settled:
  - Recursive types stay `dynamic()`: a thesis decision; recursion is open research.
  - `when x: var` → `dynamic()` is intended (Elixir docs; agreed with Castagna), not unresolved.
  - v3 translates the spec as compiled: the protocol-generated `@type t :: term()` and a
    fieldless `%Struct{}` (stored with every field `term()`) translate exactly.
- mint's 57 v3 findings: 44 from struct fields typed `term()` (fieldless `%S{}`, true against
  the compiled spec), 6 from `Frame.encode(tuple())` (spec wider than the body), 6 genuine spec
  inconsistencies (a `put_new` spec written above `put_new_lazy`; `Negotiate.upgrade`,
  `Util.inet_opts` and `HTTP.connect` disagreeing with their callees), 1 fork imprecision
  (`1 + :queue.len(...)` inferred `float() or integer()`).
- Step 4: beam is the default source for `migrate/2` and `mix type.migrate`; `--source source`
  keeps v1 (and `--source source --translate-only` needs no fork). 98 tests pass (93 without
  the fork).
- v1 → v3 on the corpus: contracts with an unresolved type 84.5% → 53.4%, unresolved leaves
  14.1% → 4.3%, findings 75 → 145, dynamic bodies 317 → 366. Both SPEC §6 success criteria met.
  What stays gradual in v3 is mostly recursion (incl. the one-level `iolist` cut-off), type
  variables and 4 records.
- Fixed: `Code.Typespec.spec_to_quoted/2` restores `when d: var` for type variables, except
  one used only as a local type's parameter (`t(d)`: its `collect_vars/1` has no `user_type`
  clause; seen on Elixir 1.19.5, 1.20.5, 1.21.0-dev). The bare `d` was read as an unknown local
  type (still `dynamic()`; 58 ecto leaves the bench labelled "other"). `Source.Beam` now puts
  the constraint back. The baseline text now defines dynamic bodies as gradual returns
  compatible with the contract (`dynamic()` or `dynamic(X)` overlapping it).
- `mix type.migrate` takes several projects; `--results FILE` appends one JSON line per project,
  and a build failure (or crash) is recorded there instead of ending the run.
- HashNuke/hound did not build: certifi 2.0.0 lists `certs_spec` in `extra_src_dirs`, and
  rebar3 3.28 recreates that directory empty in `_build`, where certifi's parse transform reads
  `cacerts.pem`. The corpus copy of `deps/` is intact (a fresh `mix deps.get` gives identical
  files and the same error), and hackney 1.9.0 pins certifi 2.0.0 exactly.
  `Checker.patch_certifi/1` now points the parse transform at the file in `deps/`, in the work
  dir only. hound: 82 contracts, 6 findings, 68 dynamic bodies. mbta/gtfs_realtime_viz has the
  same certifi (not run yet).
- Multi-project and `--results` runs delete each project's default work dir once it is recorded
  (`--keep-work-dirs` keeps them; a given `--work-dir` is never deleted).
- The default image now has a C toolchain, cmake, pkg-config and Rust for native dependencies; the
  service deploys from the smaller `service` stage (`build-target` in `fly.toml`).
- `--results` records a verdict per `@spec` and arity (`ElixirTypeMigrator.verdicts/2`):
  `pass`, `dynamic`, `fail` or `not_placed`. `bench/compare_thesis.exs` compares a run with the
  thesis dataset.
- Fixed: warnings from an umbrella's apps were dropped, because the compiler names their files
  relative to the app, so umbrella projects seemed to have none.
- Projects that turn warnings into errors are now compiled with `--no-warnings-as-errors`.
- Fixed: projects with `build_per_environment: false` (elixir, elixir-ls, db_connection) build into
  `_build/shared`, and dialyxir has a copy of itself in `deps/`; all four reported no specs.
- faker 0.17 to 0.19.0-alpha.1 has raw U+0085, U+2028 and U+2029 in strings, which Elixir 1.21 rejects.
  The corpus run mounts the thesis copy's hand-patched `string.ex`; the tool itself does not.
- Specs that passed in the thesis and fail now (536 outside umbrellas, 273 of 401 projects run):
  262 are return mismatches, 179 argument mismatches, the rest smaller kinds. In 422 of them the thesis
  type contained `dynamic()`, often for a struct it did not resolve. Samples include real errors
  (ex_sdp's `:errror` in a spec, a `nil` the spec leaves out) and strict `term()` (mint's `@opaque`
  struct fields are `term()`, so `conn.transport.setopts/2` is rejected).
- Fixed: a project that forces coloured output (`config :elixir, ansi_enabled: true`; only
  mbta/dotcom in the corpus) had all its warnings merged into one finding.
