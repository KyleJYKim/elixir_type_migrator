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
- Next: decide the unresolved-return rule; `mix type.migrate` on `gen_stage` (done criterion 2).
