# The image AIDEV runs this project's checks in (`environment.image` in
# .aidev/project.yaml). Checks run with the caller's uid and, for the slots that
# start the test stack (.aidev/test-stack.compose.yml), on that stack's network.
#
#   the rewriter's own base, common-ci-configuration/nginx (openresty, Alpine; the
#   tag Dockerfile.rewriter names), so endpoints/rewrite_rules.conf,
#   endpoints/rpc_arguments.lua and docker/haf_stats_nginx.conf.template are served by
#   the openresty (and its hive.rpc_form module) production runs
#   + bash, psql, python3, git, the psycopg2 module, and install_with_app_lock.py /
#     haf_app_driver.py from common-ci-configuration/psql:14-4 (the app image's base),
#     so scripts/install_app.sh runs as it does in the app image
#   + postgrest v12.2.3 (the binary docker/docker-compose-ci.yml's postgrest service runs)
#   + shellcheck 0.11.0, hadolint (the latest-alpine CI's hadolint job ran on
#     2026-10-24), the docker CLI and its compose plugin (`docker compose config` only;
#     no daemon is used)
#   + /opt/venv: tavern + pytest at the versions common-ci-configuration's
#     python-test-tools image ships (CI's tavern and unit jobs run in it or in
#     haf-app-test-runner, built on it; today pytest 9.1.1, tavern 3.7.1), read from
#     that image so they are not pinned here a second time, pyyaml, openapi-spec-validator 0.9.0; /opt/sqlfluff: sqlfluff 3.3.0;
#     /opt/openapi-venv + /opt/openapi/process_openapi.py: scripts/openapi_rewrite.sh's
#     pinned generator and venv, for its COMMON_CI_OFFLINE=1 mode
#   + /app -> /tmp/aidev-app, which .aidev/compose_lane.py points at the db/,
#     endpoints/ and scripts/ an app-image service of the CI compose files mounts
#
# Pinned: a step's verdict must not move with a new release. The Dockerfile is the
# only input (nothing is copied from the tree). Build and pin it with
# .aidev/runtime/build.sh; see .aidev/README.md.
FROM postgrest/postgrest:v12.2.3@sha256:729bf65c733b73f5b52777f0e4b853f22ed73aa67a22d38269d289779b0a8401 AS postgrest
FROM registry.gitlab.syncad.com/hive/common-ci-configuration/psql:14-4@sha256:f3ff5fbfb5e363c429bc2739952cf8d12cfaa4febe46e8707a9d39a3b9d29130 AS psql
FROM koalaman/shellcheck:v0.11.0@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d AS shellcheck
FROM hadolint/hadolint:latest-alpine@sha256:a1d49ae1a4e83c1dbad26b8c1ad7588c8bd1e04f4866b34ad3cac50335198552 AS hadolint
FROM docker:24-cli@sha256:2b62f89aaab9e4df0ff843f0d9a7bbd17340a9ba7c660ba6f40b1f00b38c2a4d AS docker
# python-test-tools:develop as of 2026-10-27. Its glibc Python 3.14 venv cannot be
# copied into this Alpine image, so only its pytest and tavern versions are taken.
FROM registry.gitlab.syncad.com/hive/common-ci-configuration/python-test-tools@sha256:6c8fd2223bb119ab10c6354349472b58e60a530ef4e13530671eac0237aa7080 AS test-tools
RUN python3 -m pip freeze | grep -iE '^(pytest|tavern)==' > /test-tools.txt \
    && test "$(wc -l < /test-tools.txt)" -eq 2

FROM registry.gitlab.syncad.com/hive/common-ci-configuration/nginx:1d952fd19118762d0e66f91953e194ff08e69bb0@sha256:ca1b31e7818d68fe66e7d63b077668495cebe1c67e9b3d9776397f586262405b

USER root
COPY --from=test-tools /test-tools.txt /opt/test-tools.txt
RUN apk add --no-cache bash coreutils findutils grep sed gawk git curl postgresql-client python3 py3-psycopg2 \
    && python3 -m venv /opt/venv \
    && /opt/venv/bin/pip install --no-cache-dir -r /opt/test-tools.txt pyyaml==6.0.3 openapi-spec-validator==0.9.0 \
    && python3 -m venv /opt/sqlfluff \
    && /opt/sqlfluff/bin/pip install --no-cache-dir sqlfluff==3.3.0 \
    && python3 -m venv /opt/openapi-venv \
    && /opt/openapi-venv/bin/pip install --no-cache-dir deepmerge==2.0 jsonpointer==3.1.1 pyyaml==6.0.3 \
    && ln -s /opt/sqlfluff/bin/sqlfluff /usr/local/bin/sqlfluff \
    && ln -s /tmp/aidev-app /app

# scripts/openapi_rewrite.sh's generator at the COMMON_CI_REF .gitlab-ci.yml pins.
ADD --checksum=sha256:8d0db49d368e21b663a905ac363eb22d54547b72200e483ae30246374233b3aa \
    https://gitlab.syncad.com/hive/common-ci-configuration/-/raw/1d952fd19118762d0e66f91953e194ff08e69bb0/haf-app-tools/python/process_openapi.py \
    /opt/openapi/process_openapi.py

COPY --from=postgrest /bin/postgrest /usr/local/bin/postgrest
COPY --from=shellcheck /bin/shellcheck /usr/local/bin/shellcheck
COPY --from=hadolint /bin/hadolint /usr/local/bin/hadolint
COPY --from=docker /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker /usr/local/libexec/docker/cli-plugins/docker-compose /usr/local/libexec/docker/cli-plugins/docker-compose
COPY --from=psql /usr/local/bin/install_with_app_lock.py /usr/local/bin/haf_app_driver.py /usr/local/bin/

RUN chmod 0644 /opt/openapi/process_openapi.py \
    && chmod -R a+rwX /usr/local/openresty/nginx

ENV HOME=/tmp PYTHONDONTWRITEBYTECODE=1 \
    PATH=/opt/venv/bin:/usr/local/openresty/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# Rebuilt 2026-12-04: the registry lost the previous build (aidev-tests@sha256:64830832...,
# tag aidev-c2a747b1cf5f1b0a). The label is a build-relevant input change, so the rebuild
# gets a tag and digest of its own and the pin moves in lockstep with its input.
LABEL org.syncad.aidev-tests.rebuilt="2026-12-04"
ENTRYPOINT []
CMD ["bash"]
