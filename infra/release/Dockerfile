FROM node:24.8.0-bookworm-slim@sha256:cadbfafeb6baf87eaaffa40b3640209c4b7fd38cebde65059d15bc39cd636b85 AS assets
WORKDIR /assets
COPY assets/package.json assets/package-lock.json ./
RUN npm ci --ignore-scripts

FROM hexpm/elixir:1.19.5-erlang-28.3.1-debian-bookworm-20260610-slim@sha256:88431cba2a104e27c22ff5e116d01f8befe246e0b655ead015fa8c3230dacf8a AS build
ARG ERL_FLAGS="+JMsingle true"
ENV ERL_FLAGS=${ERL_FLAGS}
ENV MIX_ENV=prod
WORKDIR /build
RUN apt-get update && apt-get install -y --no-install-recommends build-essential git ca-certificates && rm -rf /var/lib/apt/lists/*
COPY --from=assets /usr/local/bin/node /usr/local/bin/node
RUN mix local.hex --force && mix local.rebar --force
COPY mix.exs mix.lock ./
COPY config/config.exs config/prod.exs config/billing.exs config/
RUN mix deps.get --only prod && mix deps.compile
COPY lib lib
COPY infra/environment/worker-runtime.json infra/environment/worker-runtime.json
COPY plugins/curve_split/manifest.json plugins/curve_split/manifest.json
COPY assets assets
COPY --from=assets /assets/node_modules assets/node_modules
COPY priv priv
RUN mix compile && mix assets.deploy
COPY config/runtime.exs config/runtime.exs
COPY rel rel
RUN mix release

FROM debian:bookworm-slim@sha256:3783cc01769c7b2b1b83a5c5ad96c815348e28ed7da68e2e3687004faa906251 AS release
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates libstdc++6 libncurses6 libssl3 curl && rm -rf /var/lib/apt/lists/* && \
    groupadd --gid 10001 clay && useradd --uid 10001 --gid 10001 --no-create-home clay && \
    mkdir /work && chown 10001:10001 /work
COPY --from=build /build/_build/prod/rel/clay /opt/clay/release
COPY plugins /opt/clay/plugins
COPY infra/release/healthcheck /usr/local/bin/clay-healthcheck
ENV LANG=C.UTF-8 RELEASE_DISTRIBUTION=none CLAY_ROLE=control CLAY_HOSTED=true CLAY_WORKSPACE=/work/projects \
    CLAY_BUNDLED_PLUGINS_DIR=/opt/clay/plugins RELEASE_TMP=/work/tmp \
    CLAY_EXPORT_DIR=/work/exports
RUN chmod -R a-w /opt/clay && chmod 0555 /usr/local/bin/clay-healthcheck
USER 10001:10001
WORKDIR /work
EXPOSE 4747 444
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s CMD ["/usr/local/bin/clay-healthcheck"]
CMD ["/opt/clay/release/bin/clay", "start"]
