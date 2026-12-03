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
  - 1: `ConsumerSupervisor.start_link/2`, two arity-2 specs intersected onto one function,
    clashing with the default-argument clause of start_link/3: translator artefact.
- Report now separates "unchecked bodies" (return mismatch, inferred return exactly `dynamic()`)
  from findings. gen_stage: 3 findings (2 `:: term`, 1 start_link artefact), 9 unchecked bodies.
  57 tests pass.
