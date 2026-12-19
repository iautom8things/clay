ARG RELEASE_IMAGE=clay-release:local
ARG WORKER_IMAGE=clay-worker-design:local
FROM ${RELEASE_IMAGE} AS release
FROM ${WORKER_IMAGE}
USER root
RUN chmod -R u+w /opt/clay/release && rm -rf /opt/clay/release
COPY --from=release /opt/clay/release /opt/clay/release
RUN chmod -R a-w /opt/clay/release
