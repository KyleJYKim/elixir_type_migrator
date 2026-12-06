# Baseline (v1)

`mix run bench/baseline.exs` over the libraries in `bench/corpus.exs`. Translator
1.0.0, fork 6c6ab0e6e244, run on 2026-12-06.

- **Unresolved leaves**: type leaves the translation could not resolve, so gradual
  `dynamic()` in arguments and their upper bound in returns (v3's target: fewer). Leaves
  are counted after local types are expanded, so a contract over `Plug.Conn.t()` counts
  every field of the struct; **contracts with one** is the size-independent companion.
- **Not placed**: contracts whose `@spec` covers only a shorter arity of a function with
  default arguments; the fork annotates the full arity only, so they are not checked.
- **Findings**: contract violations; **dynamic bodies**: return mismatches whose body is
  inferred exactly `dynamic()`, rejected by the fork's strict return check.

| Library | Tag | Contracts | Not placed | Unresolved leaves | Contracts with one | Findings | Dynamic bodies |
|---|---|--:|--:|--:|--:|--:|--:|
| broadway | v1.3.1 | 29 | 0 | 41 / 680 (6.0%) | 23 (79.3%) | 3 | 6 |
| decimal | v3.2.0 | 46 | 0 | 130 / 1098 (11.8%) | 43 (93.5%) | 13 | 31 |
| ecto | v3.15.0 | 172 | 3 | 2210 / 13594 (16.3%) | 146 (84.9%) | 71 | 77 |
| flow | v1.2.4 | 34 | 1 | 448 / 3421 (13.1%) | 26 (76.5%) | 20 | 2 |
| gen_stage | v1.3.2 | 25 | 0 | 28 / 394 (7.1%) | 15 (60.0%) | 3 | 9 |
| jason | v1.4.5 | 22 | 0 | 155 / 333 (46.5%) | 22 (100.0%) | 5 | 3 |
| mint | v1.11.0 | 110 | 1 | 674 / 2005 (33.6%) | 105 (95.5%) | 54 | 22 |
| nimble_options | v1.2.0 | 5 | 0 | 2 / 87 (2.3%) | 2 (40.0%) | 1 | 2 |
| nimble_parsec | v1.4.2 | 76 | 39 | 1753 / 12057 (14.5%) | 76 (100.0%) | 7 | 2 |
| plug | v1.20.4 | 88 | 0 | 1776 / 12840 (13.8%) | 75 (85.2%) | 28 | 23 |
| **Total** | | 607 | 44 | 7217 / 46509 (15.5%) | 533 (87.8%) | 205 | 177 |
