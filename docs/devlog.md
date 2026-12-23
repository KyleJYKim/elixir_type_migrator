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
