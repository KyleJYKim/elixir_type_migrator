# elixir_type_migrator

[![CI](https://github.com/KyleJYKim/elixir_type_migrator/actions/workflows/ci.yml/badge.svg)](https://github.com/KyleJYKim/elixir_type_migrator/actions/workflows/ci.yml)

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
| `lib/service/` | Plug + Bandit: `POST /migrate`, `GET /health` | done |
| `test/fixtures/` | TypeSpec → Elixir Types cases from `type_migrator/example/` | ported |
| `Dockerfile`, `deploy/` | Image with the pinned fork (+ `deploy/patches/`); CI in `.github/workflows/` | done; deployment planned |

## Usage

```sh
TYPE_MIGRATOR_ELIXIR_BIN=/path/to/elixir/bin mix type.migrate path/to/project
mix type.migrate path/to/project --source source --translate-only   # no fork needed
```

By default the project is compiled once with the fork and its specs and types are read from
the `.beam` files (v3), so types from dependencies, Elixir and OTP resolve. `--source source`
reads the `.ex` files instead (v1).

See `mix help type.migrate` for the options.

### Docker

The image contains the pinned fork, so it runs both the service and the checker:

```sh
docker compose up                       # service on :4000
curl -X POST localhost:4000/migrate -H 'content-type: application/json' \
  -d '{"items":[{"id":"Mod.fun/2","spec":"@spec fun(integer, Keyword.t()) :: term"}]}'

docker run --rm -v "$PWD:/project:ro" elixir_type_migrator mix type.migrate /project
```

To check several projects in one run, mount their parent directory and a writable one for the
results. A project that does not build is recorded and the run goes on:

```sh
docker run --rm -v /path/to/corpus:/corpus:ro -v "$PWD/out:/out" elixir_type_migrator \
  mix type.migrate /corpus/a /corpus/b --results /out/results.jsonl
```

`results.jsonl` gets one JSON object per project (`status`, the counts and a verdict per `@spec`, or the `reason`, the
failing `dependency` and the end of the build output). Each project's working copy is deleted
once it is recorded; `--keep-work-dirs` keeps them.

`POST /migrate` allows 30 requests per minute per client; over that it answers 429 with
`retry-after`. Service settings (environment variables):

| Variable | Default | |
|---|---|---|
| `PORT` | `4000` | listening port |
| `TYPE_MIGRATOR_RATE_LIMIT` | `30` | `/migrate` requests per minute per client |
| `TYPE_MIGRATOR_CLIENT_IP_HEADER` | unset | behind a proxy, the header with the client address (e.g. `fly-client-ip`, `x-forwarded-for`); unset, every client counts as the proxy |

### Public demo (Fly.io)

Live at **https://elixir-type-migrator.fly.dev**: open it in a browser to translate specs in a
web page, or call the API (`POST /migrate`, `GET /health`) directly:

```sh
curl -X POST https://elixir-type-migrator.fly.dev/migrate -H 'content-type: application/json' \
  -d '{"items":[{"id":"Mod.fun/2","spec":"@spec fun(integer, Keyword.t()) :: term"}]}'
```

The service is deployed to [Fly.io](https://fly.io) from `fly.toml`. The image is built on Fly's
builders. The machine stops when idle and starts on the next request. To deploy:

```sh
brew install flyctl && fly auth login
fly apps create elixir-type-migrator     # once
fly deploy --ha=false                     # one machine, so the rate limit is not split
curl https://elixir-type-migrator.fly.dev/health
```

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
