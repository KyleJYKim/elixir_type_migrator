# Backlog

Ideas parked until v1.0 is deployed (scope stays fixed until then).

- **Evaluation** (cut from v1 on 11-11-2026): labelled sample of ~200 checker warnings
  (code bug / spec bug / translator artefact / checker limitation), precision, comparison with
  Dialyzer, a `mix type.eval` corpus report.
- **Translating a hand-written `:: term`**: `term()` (exact) or `dynamic()`? Exact makes every
  `GenServer.call` wrapper with a narrower spec warn (e.g. `GenStage.estimate_buffered_count/2`).
  Ask Guillaume Duboc.
- **Upstream the arity fix** in `Module.Types.Descr.map_update/5` (fork commit 6c6ab0e).
- **Ask Guillaume Duboc** (same email as the `:: term` question): should an asserted return accept
  a body inferred as `dynamic()`? Under strict subtyping 9 of 12 gen_stage warnings are
  "unchecked bodies" (`GenServer.call` wrappers).
- **Before the public demo (20 Dec):** per-IP rate limiting for `POST /migrate`. (Atom
  exhaustion is handled: unknown names parse as a bounded pool of placeholders, and the
  service answers 503 above 90% of the atom table.)
