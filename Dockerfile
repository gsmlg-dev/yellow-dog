ARG MIX_RELEASE_NAME=yellow_dog_worker

# Vize requires glibc 2.43 on GNU/Linux. Build on the host architecture and
# copy only static files into the Debian release builder.
FROM --platform=$BUILDPLATFORM docker.io/library/elixir:1.19-slim AS asset-tools
FROM --platform=$BUILDPLATFORM docker.io/library/ubuntu:26.04 AS management-assets
COPY --from=asset-tools /usr/local/ /usr/local/
WORKDIR /app
ENV MIX_ENV=assets LANG=C.UTF-8
RUN apt-get update && \
    apt-get install -y --no-install-recommends build-essential ca-certificates cmake git libtinfo6 libssl3t64 && \
    rm -rf /var/lib/apt/lists/* && \
    mix local.hex --force && mix local.rebar --force
COPY . .
RUN --mount=type=cache,target=/root/.cache \
    --mount=type=cache,target=/root/.npm_ex \
    mix deps.get --only assets --check-locked && mix assets.deploy

FROM docker.io/library/elixir:1.19-slim AS base

ENV MIX_ENV=prod
WORKDIR /app
ARG MIX_RELEASE_NAME=yellow_dog_worker
ARG RELEASE_VERSION=1.2.0
ARG YELLOW_DOG_BUILD_GIT_REF
ARG YELLOW_DOG_BUILD_GIT_COMMIT
ARG YELLOW_DOG_RELEASE_TIME

RUN case "${MIX_RELEASE_NAME}" in \
      yellow_dog_management|yellow_dog_worker) ;; \
      *) echo "invalid MIX_RELEASE_NAME: ${MIX_RELEASE_NAME}" >&2; exit 1 ;; \
    esac

RUN apt-get update && \
    apt-get install -y --no-install-recommends build-essential ca-certificates cargo git rustc && \
    rm -rf /var/lib/apt/lists/* && \
    mix local.hex --force && mix local.rebar --force

COPY . .

FROM base AS yellow_dog_worker-builder

FROM base AS yellow_dog_management-builder
COPY --from=management-assets /app/apps/yellow_dog_management/priv/static/ /management-assets/
ENV YELLOW_DOG_MANAGEMENT_ASSETS=/management-assets

FROM ${MIX_RELEASE_NAME}-builder AS builder
RUN mix deps.get --only prod && \
    mix compile --warnings-as-errors && \
    mix release "${MIX_RELEASE_NAME}" --version "${RELEASE_VERSION}" --overwrite

FROM docker.io/library/debian:trixie-slim
ARG MIX_RELEASE_NAME=yellow_dog_worker
ARG RELEASE_VERSION=1.2.0
ENV MIX_RELEASE_NAME="${MIX_RELEASE_NAME}"
ENV LANG=C.UTF-8
ENV RELEASE_DISTRIBUTION=none
WORKDIR /app

LABEL org.opencontainers.image.source="https://github.com/gsmlg-dev/yellow-dog"
LABEL org.opencontainers.image.version="${RELEASE_VERSION}"
LABEL org.opencontainers.image.title="${MIX_RELEASE_NAME}"

RUN case "${MIX_RELEASE_NAME}" in \
      yellow_dog_management|yellow_dog_worker) ;; \
      *) echo "invalid MIX_RELEASE_NAME: ${MIX_RELEASE_NAME}" >&2; exit 1 ;; \
    esac && \
    apt-get update && \
    apt-get install -y --no-install-recommends \
      ca-certificates coreutils libatomic1 libncursesw6 libstdc++6 openssl util-linux && \
    if [ "${MIX_RELEASE_NAME}" = "yellow_dog_management" ]; then \
      apt-get install -y --no-install-recommends postgresql-client inotify-tools; \
    fi && \
    rm -rf /var/lib/apt/lists/*

COPY --from=builder /app/_build/prod/rel/${MIX_RELEASE_NAME} /app
RUN ln -s "/app/bin/${MIX_RELEASE_NAME}" /usr/local/bin/yellow_dog_release
EXPOSE 53/tcp 53/udp 4270/tcp 4280/tcp
ENTRYPOINT ["/usr/local/bin/yellow_dog_release"]
CMD ["start"]
