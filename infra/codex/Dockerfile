ARG RELEASE_IMAGE=clay-release:local
ARG WORKER_IMAGE=clay-worker:local
ARG CODEX_IMAGE=clay-codex:local
FROM ${RELEASE_IMAGE} AS release
FROM ${CODEX_IMAGE} AS codex
FROM ${WORKER_IMAGE}
USER root
RUN mkdir -p /work/tmp && chmod 1777 /work/tmp && \
    apt-get update && apt-get install -y --no-install-recommends zstd && \
    rm -rf /var/lib/apt/lists/*
RUN chmod -R u+w /opt/clay/release && rm -rf /opt/clay/release
COPY --from=release /opt/clay/release /opt/clay/release
COPY --from=codex /opt/codex /opt/codex
RUN chmod -R a-w /opt/clay/release /opt/codex && ln -s /opt/codex/bin/codex /usr/local/bin/codex
ENV CLAY_CODEX=/opt/codex/bin/codex
