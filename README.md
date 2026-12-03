# elixir_type_migrator

Suggests set-theoretic type signatures for Elixir functions with a fine-tuned code model,
then verifies each suggestion with the Elixir type checker. Built on my M.Sc. thesis with [type_migrator](https://github.com/KyleJYKim/type_migrator) and [type_migrator_with_llm](https://github.com/KyleJYKim/type_migrator_with_llm) repos.

Status: **pre-alpha** — see [docs/SPEC.md](docs/SPEC.md) for the v1 plan.

## Layout

| Path | Layer | Status |
| --- | --- | --- |
| `lib/source/` | Source: find `.ex` files, parse them to ASTs | ported |
| `lib/type_table/` | TypeTable: user-defined types, unresolved → `dynamic()` | ported |
| `lib/translator/` | Translator: TypeSpec AST → Elixir Types (no I/O) | ported |
| `lib/emitter/` | Emitter: render as `@assert_type_form …` | ported |
| `lib/checker/` | Checker: compile with the fork, collect warnings | done |
| `lib/mix/tasks/type.migrate.ex` | `mix type.migrate` | done |
| `lib/service/` | Plug + Bandit: `POST /migrate`, `GET /health` | planned |
| `test/fixtures/` | TypeSpec → Elixir Types cases from `type_migrator/example/` | ported |
| `deploy/` | Docker, CI, deployment | planned |

## Usage

```sh
TYPE_MIGRATOR_ELIXIR_BIN=/path/to/elixir/bin mix type.migrate path/to/project
mix type.migrate path/to/project --translate-only   # no fork needed
```

See `mix help type.migrate` for the options.

## Development

```sh
mix test
```

The translator runs on stock Elixir 1.20.5 (`.tool-versions`). The checker needs the pinned
`gldubc/elixir` fork (see [SPEC §4](docs/SPEC.md#4-starting-assets)); tests tagged `:fork`
run only when it is given:

```sh
TYPE_MIGRATOR_ELIXIR_BIN=/path/to/elixir/bin mix test
```
