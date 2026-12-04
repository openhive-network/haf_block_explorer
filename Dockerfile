# syntax=registry.gitlab.syncad.com/hive/common-ci-configuration/dockerfile:1.11
# Pinned to a c-c-c develop SHA tag: the base ships python3 + py3-psycopg2,
# /usr/local/bin/install_with_app_lock.py (the wrapper used by install_app.sh) and
# haf_app_driver.py, which must accept --process-python (3839feb0) for
# process_blocks.sh's BTRACKER_SYNC_PARALLELISM > 1. tests/image_driver_options
# checks the built image's driver against the options process_blocks.sh passes.
ARG PSQL_CLIENT_VERSION=3839feb0c30846aa3ae262143f216a3c1a0fa20b
FROM registry.gitlab.syncad.com/hive/common-ci-configuration/psql:$PSQL_CLIENT_VERSION AS psql

FROM psql as daemontools
USER root
RUN <<EOF
    set -e
    echo http://dl-cdn.alpinelinux.org/alpine/edge/community > /etc/apk/repositories
    apk --no-cache add daemontools-encore
EOF

FROM psql as version-calculcation
ARG API_VERSION="dev"
USER root
# Replace haf_admin (UID 1000 in base image) with hived
RUN deluser haf_admin 2>/dev/null || true && adduser -D -u 1000 -G users -h /home/hived hived
USER hived

COPY --chown=hived:users . /home/hived/src
WORKDIR /home/hived/src
RUN find . -name 'endpoint_schema.sql' -o -name 'hafah_openapi.sql' | while read -r f; do \
         sed -i 's|"version": "[^"]*"|"version": "'"$API_VERSION"'"|' "$f"; \
         sed -i 's|^  version: .*|  version: '"$API_VERSION"'|' "$f"; \
       done

FROM psql as full

ARG BUILD_TIME
ARG GIT_COMMIT_SHA
ARG GIT_CURRENT_BRANCH
ARG GIT_LAST_LOG_MESSAGE
ARG GIT_LAST_COMMITTER
ARG GIT_LAST_COMMIT_DATE
LABEL org.opencontainers.image.created="$BUILD_TIME"
LABEL org.opencontainers.image.url="https://hive.io/"
LABEL org.opencontainers.image.documentation="https://gitlab.syncad.com/hive/haf_block_explorer"
LABEL org.opencontainers.image.source="https://gitlab.syncad.com/hive/haf_block_explorer"
#LABEL org.opencontainers.image.version="${VERSION}"
LABEL org.opencontainers.image.revision="$GIT_COMMIT_SHA"
LABEL org.opencontainers.image.licenses="MIT"
LABEL org.opencontainers.image.ref.name="HAF Block Explorer"
LABEL org.opencontainers.image.title="HAF Block Explorer Image"
LABEL org.opencontainers.image.description="Runs HAF Block Explorer application"
LABEL io.hive.image.branch="$GIT_CURRENT_BRANCH"
LABEL io.hive.image.commit.log_message="$GIT_LAST_LOG_MESSAGE"
LABEL io.hive.image.commit.author="$GIT_LAST_COMMITTER"
LABEL io.hive.image.commit.date="$GIT_LAST_COMMIT_DATE"

COPY --from=daemontools /usr/bin/tai64n /usr/bin/tai64nlocal /usr/bin/

USER root

RUN <<EOF
  set -e
  apk --no-cache add curl
  deluser haf_admin 2>/dev/null || true
  adduser -D -u 1000 -G users -h /home/hived hived
  mkdir -p /home/hived/haf_block_explorer/scripts
  mkdir -p /home/hived/haf_block_explorer/queries
  mkdir -p /home/hived/haf_block_explorer/postgrest
  mkdir -p /home/hived/haf_block_explorer/haf/scripts
  mkdir -p /home/hived/haf_block_explorer/submodules/btracker/scripts
  mkdir /app
  chown -R hived:users /home/hived /app
EOF

USER hived

COPY --chown=hived:users docker/scripts/block-processing-healthcheck.sh /app/

COPY --chown=hived:users backend /home/hived/haf_block_explorer/backend
COPY --from=version-calculcation --chown=hived:users /home/hived/src/endpoints /home/hived/haf_block_explorer/endpoints
COPY --chown=hived:users db /home/hived/haf_block_explorer/db

COPY --chown=hived:users scripts/install_app.sh /home/hived/haf_block_explorer/scripts/install_app.sh
COPY --chown=hived:users scripts/process_blocks.sh /home/hived/haf_block_explorer/scripts/process_blocks.sh
# process_blocks.sh's range processor when BTRACKER_SYNC_PARALLELISM > 1, where app-setup mounts
# the balance tracker's install scripts. The rest of the submodule stays out of the image.
COPY --chown=hived:users submodules/btracker/scripts/btracker_parallel.py /home/hived/haf_block_explorer/submodules/btracker/scripts/btracker_parallel.py
COPY --chown=hived:users scripts/uninstall_app.sh /home/hived/haf_block_explorer/scripts/uninstall_app.sh
COPY --chown=hived:users scripts/generate_version_sql.sh /home/hived/haf_block_explorer/scripts/generate_version_sql.sh
COPY --chown=hived:users docker/scripts/docker_entrypoint.sh /home/hived/haf_block_explorer/scripts/docker_entrypoint.sh
# install_app.sh records this commit as the application version. It is an environment
# variable rather than a file generated from .git so that AIDEV's publish (a git archive
# export, no .git) can stamp it into an image it reuses unchanged for a later commit.
ENV HAFBE_GIT_HASH="$GIT_COMMIT_SHA"

WORKDIR /home/hived/haf_block_explorer/scripts

SHELL ["/bin/bash", "-c"]

ENTRYPOINT ["/home/hived/haf_block_explorer/scripts/docker_entrypoint.sh"]