# syntax=docker/dockerfile:1
#
# elixir_type_migrator: the migrate service, plus `mix type.migrate` with the
# pinned gldubc/elixir fork for checking projects.
#
#   docker compose up                      # service on :4000
#   docker run --rm -v "$PWD:/project" elixir_type_migrator mix type.migrate /project
#
# The default image can also build dependencies with native code; the web service
# never builds anything, so it is deployed from the smaller `service` stage.

ARG OTP_VERSION=28.1

# --- 1. The fork, built once and cached as its own stage ---------------------
FROM erlang:${OTP_VERSION} AS fork

# gldubc/elixir `typespec-translation` at the commit the tool is tested with,
# plus the local patches (deploy/patches: the arity fix, and reporting returns
# that are only dynamically compatible apart). Bump both together.
ARG FORK_REPO=https://github.com/gldubc/elixir.git
ARG FORK_SHA=3684a541ed2ce9f83cd74fd46a7bae69081f017b

WORKDIR /opt/elixir
COPY deploy/patches/ /tmp/patches/
RUN git init -q . \
 && git remote add origin "$FORK_REPO" \
 && git fetch -q --depth 1 origin "$FORK_SHA" \
 && git checkout -q FETCH_HEAD \
 && for p in /tmp/patches/*.patch; do git apply "$p"; done \
 && make compile \
 && rm -rf .git lib/*/test

# --- 2. The app ---------------------------------------------------------------
FROM erlang:${OTP_VERSION} AS build

COPY --from=fork /opt/elixir /opt/elixir
ENV PATH=/opt/elixir/bin:$PATH MIX_ENV=prod LANG=C.UTF-8
RUN mix local.hex --force && mix local.rebar --force

WORKDIR /app
COPY mix.exs mix.lock ./
RUN mix deps.get --only prod && mix deps.compile
COPY lib lib
COPY priv priv
RUN mix compile

# --- 3. The service -----------------------------------------------------------
FROM erlang:${OTP_VERSION}-slim AS service

# git: the analysed project's git deps; rsync: the Checker's work dir; curl: healthcheck.
RUN apt-get update \
 && apt-get install -y --no-install-recommends git rsync curl ca-certificates \
 && rm -rf /var/lib/apt/lists/*

COPY --from=build /opt/elixir /opt/elixir
COPY --from=build /root/.mix /root/.mix
COPY --from=build /app /app

ENV PATH=/opt/elixir/bin:$PATH MIX_ENV=prod LANG=C.UTF-8 \
    TYPE_MIGRATOR_ELIXIR_BIN=/opt/elixir/bin PORT=4000
WORKDIR /app
EXPOSE 4000

HEALTHCHECK --interval=10s --timeout=3s --start-period=20s \
  CMD curl -fsS "http://localhost:${PORT}/health" || exit 1

CMD ["env", "TYPE_MIGRATOR_SERVE=true", "mix", "run", "--no-halt", "--no-compile"]

# --- 4. The checker (default) -------------------------------------------------
# Toolchains for dependencies with native code: make and a C compiler (elixir_make,
# bundlex), cmake, pkg-config, and Rust (rustler; Debian's is too old for current crates).
FROM service AS checker

COPY --from=rust:1.90-slim-bookworm /usr/local/cargo /usr/local/cargo
COPY --from=rust:1.90-slim-bookworm /usr/local/rustup /usr/local/rustup
ENV CARGO_HOME=/usr/local/cargo RUSTUP_HOME=/usr/local/rustup PATH=/usr/local/cargo/bin:$PATH

RUN --mount=type=tmpfs,target=/var/lib/apt/lists \
    apt-get update \
 && apt-get install -y --no-install-recommends build-essential cmake pkg-config
