ARG CLAY_RELEASE_IMAGE=clay-release:local
FROM ${CLAY_RELEASE_IMAGE} AS release
FROM ghcr.io/astral-sh/uv:0.9.26@sha256:08a7428e3daeb4ff634fe06d3d9aec278579e88f770b5d141e5a408cb998f40a AS uv
FROM python:3.12.12-slim-bookworm@sha256:2986c55feb36e6cae00fa1fefb454283e4b33f35e75ff8bdd123b134130be301 AS base
ARG SOURCE_DATE_EPOCH=1790812800
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 UV_PYTHON_DOWNLOADS=never UV_NO_CACHE=1
COPY --from=uv /uv /usr/local/bin/uv
RUN rm /etc/apt/sources.list.d/debian.sources && \
    printf 'deb [check-valid-until=no] https://snapshot.debian.org/archive/debian/20261001T000000Z bookworm main\ndeb [check-valid-until=no] https://snapshot.debian.org/archive/debian-security/20261001T000000Z bookworm-security main\n' > /etc/apt/sources.list && \
    apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates fonts-dejavu-core fontconfig libgl1-mesa-dri libglx-mesa0 \
      libegl1 libopengl0 libglu1-mesa libxrender1 libxkbcommon-x11-0 libxcb-cursor0 \
      libharfbuzz0b x11-utils libdbus-1-3 libxi6 libxrandr2 libxinerama1 libxcursor1 libgomp1 xvfb xauth && \
    rm -rf /var/lib/apt/lists/* /var/log/* /var/cache/fontconfig/* /var/cache/ldconfig/aux-cache

FROM base AS tools
RUN apt-get update && apt-get install -y --no-install-recommends curl git squashfs-tools && rm -rf /var/lib/apt/lists/*
COPY infra/worker-images/extract-appimage.py /opt/extract-appimage.py
WORKDIR /opt/downloads
RUN curl -fSL https://files.openscad.org/snapshots/OpenSCAD-2026.09.29-x86_64.AppImage -o openscad.AppImage && \
    echo 'bae042240484a2c972688d8bb714c04b3422a4d731b3c573e104b3a21854d23c  openscad.AppImage' | sha256sum -c - && \
    python /opt/extract-appimage.py openscad.AppImage /opt/openscad >/dev/null && rm openscad.AppImage
COPY py /opt/clay/py
COPY plugins /opt/clay/plugins
COPY infra/worker-images/prepare-runtime.py /opt/prepare-runtime.py
RUN uv sync --frozen --no-dev --no-editable --project /opt/clay/py && \
    uv sync --frozen --no-dev --project /opt/clay/plugins/repair && \
    uv sync --frozen --no-dev --project /opt/clay/plugins/step_import && \
    uv sync --frozen --no-dev --project /opt/clay/plugins/gridfinity_label && \
    uv run --no-sync --project /opt/clay/py python /opt/clay/plugins/texture/make_textures.py && \
    find /opt/clay -type f -path '*/.venv/*/uv_cache.json' -delete && \
    find /opt/clay -type f -path '*/.venv/*/*.dist-info/RECORD' -exec sed -i '/uv_cache\.json,/d' '{}' + && \
    find /opt/clay -type d -name __pycache__ -prune -exec rm -rf '{}' + && \
    python /opt/prepare-runtime.py && \
    rm -rf /opt/openscad/usr/include && \
    chmod -R a-w /opt/clay /opt/openscad

FROM base AS codex
COPY priv/agent/codex.json /tmp/codex-pin.json
COPY infra/worker-images/install-codex.py /tmp/install-codex.py
RUN python /tmp/install-codex.py /tmp/codex-pin.json /opt/codex

FROM tools AS bambu
RUN curl -fSL https://github.com/bambulab/BambuStudio/releases/download/v02.08.02.61/BambuStudio_ubuntu22.04-v02.08.02.61-20260820225108.AppImage -o bambu.AppImage && \
    echo '69426a59682574591590f51c913d3889baa19252d1c8e9fcae2497eb0ed6bf92  bambu.AppImage' | sha256sum -c - && \
    python /opt/extract-appimage.py bambu.AppImage /opt/bambu >/dev/null && chmod -R a-w /opt/bambu

FROM base AS design_tools
ENV CLAY_HOSTED=true CLAY_ROLE=worker UV_NO_SYNC=1 UV_OFFLINE=1 \
    CLAY_WORKSPACE=/work/projects CLAY_PY_PROJECT=/opt/clay/py CLAY_BUNDLED_PLUGINS_DIR=/opt/clay/plugins RELEASE_TMP=/work/tmp \
    HOME=/work/home TMPDIR=/work/tmp XDG_CACHE_HOME=/work/cache XDG_CONFIG_HOME=/work/config \
    MPLCONFIGDIR=/work/cache/matplotlib QT_QPA_PLATFORM=xcb LIBGL_ALWAYS_SOFTWARE=1 \
    CLAY_FONT=/opt/clay/py/.venv/lib/python3.12/site-packages/matplotlib/mpl-data/fonts/ttf/DejaVuSans.ttf \
    OPENSCADPATH=/opt/clay/plugins/bosl2/lib:/opt/clay/plugins/compliant/lib:/opt/clay/plugins/gridfinity/lib:/opt/clay/plugins/threadlib/lib:/opt/clay/plugins/threads_scad/lib \
    CLAY_OPENSCAD=/usr/local/bin/openscad CLAY_CODEX=/opt/codex/bin/codex CLAY_BAMBU_CLI="" RELEASE_DISTRIBUTION=none
COPY --from=codex /opt/codex /opt/codex
COPY --from=tools /opt/openscad /opt/openscad
COPY --from=tools /opt/clay /opt/clay
COPY infra/worker-images/openscad /usr/local/bin/openscad
COPY infra/worker-images/entrypoint /usr/local/bin/clay-worker
COPY infra/worker-images/supervisor.py /usr/local/lib/clay-worker-supervisor.py
COPY infra/worker-images/session /usr/local/bin/clay-worker-session
COPY infra/worker-images/benchmark.py /opt/clay/benchmark.py
RUN apt-get -o Acquire::https::Timeout=30 -o Acquire::Retries=1 update && apt-get install -y --no-install-recommends libncurses6 libssl3 util-linux zstd && rm -rf /var/lib/apt/lists/* && \
    ln -s /opt/codex/bin/codex /usr/local/bin/codex && \
    groupadd --gid 10001 clay && useradd --uid 10001 --gid 10001 --no-create-home clay && \
    mkdir /work && chown 10001:10001 /work && \
    rm -rf /usr/local/include /usr/local/lib/python3.12/ensurepip /usr/local/lib/python3.12/site-packages/pip* /usr/local/bin/pip* && \
    rm -rf /tmp /var/tmp && ln -s /work/tmp /tmp && ln -s /work/tmp /var/tmp && \
    chmod 0444 /opt/clay/benchmark.py && chage --lastday 0 clay && \
    rm -rf /var/log/* && chmod 0555 /usr/local/bin/openscad /usr/local/bin/clay-worker /usr/local/bin/clay-worker-session && \
    chmod 0444 /usr/local/lib/clay-worker-supervisor.py && \
    printf '2199023255552\n' > /etc/clay-worker-address-space && chmod 0444 /etc/clay-worker-address-space
USER root
ENV LANG=C.UTF-8
WORKDIR /work
VOLUME ["/work"]
ENTRYPOINT ["/usr/local/bin/clay-worker"]
HEALTHCHECK --interval=30s --timeout=5s CMD ["sh", "-c", "kill -0 1"]
CMD ["/opt/clay/release/bin/clay", "start"]

FROM design_tools AS design
# Codex's code-mode host needs the 2 TiB release limit; every command Clay runs
# keeps the 3.5 GiB it had (Clay.Process). Export's Bambu Studio and Chromium
# need the large space, so this is design's alone.
ENV CLAY_COMMAND_ADDRESS_SPACE=3758096384
COPY --from=release /opt/clay/release /opt/clay/release

FROM design_tools AS export
USER root
RUN mkdir -p /work/tmp && chmod 1777 /work/tmp && apt-get update && apt-get install -y --no-install-recommends \
    chromium ffmpeg libgtk-3-0 libwebkit2gtk-4.1-0 libgstreamer-plugins-base1.0-0 \
    libsecret-1-0 libnss3 libasound2 libxss1 libnotify4 libgstreamer1.0-0 libfuse2 && \
    rm -rf /var/lib/apt/lists/* /var/log/* /var/cache/fontconfig/* /var/cache/ldconfig/aux-cache && \
    rm -f /etc/machine-id /var/lib/dbus/machine-id && rm -rf /var/lib/systemd/random-seed && \
    for file in /etc/shadow /etc/shadow-; do \
      awk 'BEGIN {FS=OFS=":"} {$3=0; print}' "$file" > /etc/shadow.fixed && \
      cat /etc/shadow.fixed > "$file" || exit 1; \
    done && rm /etc/shadow.fixed
COPY --from=bambu /opt/bambu /opt/bambu
COPY infra/worker-images/bambu-studio /usr/local/bin/bambu-studio
COPY infra/worker-images/clay-chromium /usr/local/bin/clay-chromium
ENV CLAY_BAMBU_CLI=/usr/local/bin/bambu-studio \
    CLAY_BAMBU_PROFILES_ROOT=/opt/bambu/resources/profiles/BBL CLAY_BAMBU_VERSION=02.08.02.61 \
    CLAY_CHROME=/usr/local/bin/clay-chromium
RUN chmod 0555 /usr/local/bin/bambu-studio /usr/local/bin/clay-chromium && \
    printf '2199023255552\n' > /etc/clay-worker-address-space && chmod 0444 /etc/clay-worker-address-space
USER root
COPY --from=release /opt/clay/release /opt/clay/release
