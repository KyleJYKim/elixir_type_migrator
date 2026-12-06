# Backlog

Ideas parked until v1.0 is deployed (scope stays fixed until then).

- **Evaluation** (cut from v1 on 11-11-2026): labelled sample of ~200 checker warnings
  (code bug / spec bug / translator artefact / checker limitation), precision, comparison with
  Dialyzer, a `mix type.eval` corpus report.
- **Upstream the arity fix** in `Module.Types.Descr.map_update/5` (fork commit 6c6ab0e).
- **Ask Guillaume Duboc:** the fork checks asserted returns with strict `subtype?` (3684a541),
  so a body inferred as `dynamic()` never passes, although gradual typing treats `dynamic()` as
  compatible unless disjoint. Is that intended for `@assert_type_form`? 9 of 12 gen_stage warnings
  are such "dynamic bodies" (`GenServer.call` wrappers).
- **Public demo:** check from a second network that two visitors get separate rate-limit counts
  (`fly-client-ip`); only one client has been tested.
