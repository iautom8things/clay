# Clay Local: the control role on the worker toolchain image.
ARG CLAY_WORKER_IMAGE=clay-local-worker
FROM ${CLAY_WORKER_IMAGE}
USER root
COPY infra/local/start /usr/local/bin/clay-local
COPY infra/local/secrets /usr/local/bin/clay-local-secrets
COPY infra/local/healthcheck /usr/local/bin/clay-local-healthcheck
RUN chmod 0555 /usr/local/bin/clay-local /usr/local/bin/clay-local-secrets /usr/local/bin/clay-local-healthcheck
# A turn's agent can write HOME: no Python loads its user site.
ENV CLAY_ROLE=control CLAY_HOSTED=false CLAY_LOCAL=true CLAY_BIND_IP=0.0.0.0 PORT=4747 \
    CLAY_CHATGPT_FILE=/work/local/chatgpt.json PYTHONNOUSERSITE=1
USER 10001:10001
# HOME, a tmpfs: nothing a turn leaves in the working directory outlives a restart.
WORKDIR /work/home
EXPOSE 4747
ENTRYPOINT ["/usr/local/bin/clay-local"]
CMD []
HEALTHCHECK --interval=10s --timeout=5s --start-period=60s --retries=12 \
    CMD ["/usr/local/bin/clay-local-healthcheck"]
# Recorded by the acceptance run; `git describe --always --dirty` says what was built.
ARG CLAY_SOURCE_COMMIT=unknown
LABEL org.opencontainers.image.revision=$CLAY_SOURCE_COMMIT
