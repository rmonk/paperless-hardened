# check=skip=InvalidDefaultArgInFrom

# Hardened paperless-ngx: upstream's published image for the same release (pinned by digest),
# with current Debian packages, patched Python packages, and the `paperless` user moved off
# uid 1000. paperless itself (/usr/src/paperless), the s6-overlay init and services, the
# entrypoint, ENV, VOLUMEs and layout are upstream's.
#
# Changes:
#   * Debian packages: `apt-get upgrade` from trixie-security (MariaDB/PostgreSQL client libs,
#     Kerberos, apt, gpgme, zstd, ...), rebuilt weekly
#   * Python: packages in hardening/python-floors.txt raised to a minimum version with the
#     image's own uv, everything else held at upstream's versions; binary wheels only
#   * system pip removed (paperless never runs it at runtime; upstream installs with uv); this
#     also drops pip's vendored msgpack/setuptools/urllib3
#   * gosu removed (nothing calls it: the s6 services drop privileges with s6-setuidgid)
#   * user/group `paperless` moved from 1000:1000 to 8000:8000 (uid 1000 is a real user on
#     the hosts this runs on). Started as root (upstream's default), init-folders chowns the
#     data/media/consume/export volumes to `paperless` on every start, so existing volumes
#     owned by 1000 move over by themselves. USERMAP_UID/USERMAP_GID still work.
#   * a HEALTHCHECK (upstream's image has none)
#
# Build args come from build/build-args (scripts/prepare.sh).

# No default on purpose: the base must be the digest-pinned ref from build/build-args, and a
# build without it should fail rather than pull an unpinned image.
ARG UPSTREAM_IMAGE

FROM scratch AS hardening
COPY hardening/ /

FROM ${UPSTREAM_IMAGE}

ARG UPSTREAM_VERSION
ARG UPSTREAM_DIGEST
ARG EXCLUDE_NEWER
ARG HARDENED_VERSION=dev
ARG HARDENED_SOURCE=
ARG PAPERLESS_UID=8000
ARG PAPERLESS_GID=8000

USER root
# Anchors: fail instead of shipping something that only looks hardened if upstream changes how
# the image starts. The uid move relies on init-folders chowning to the `paperless` user by
# name in its root branch, and on the services dropping to that user by name.
RUN set -eux; \
    s6=/etc/s6-overlay/s6-rc.d; \
    grep -q '^13\.' /etc/debian_version; \
    [ "$(cd /usr/src/paperless/src && python3 -c 'from paperless.version import __full_version_str__ as v; print(v)')" = "${UPSTREAM_VERSION#v}" ]; \
    [ "$(id -u paperless):$(id -g paperless)" = "1000:1000" ]; \
    grep -qF -- '-exec chown --changes paperless:paperless {} +' "$s6/init-folders/run"; \
    grep -qF 'declare -r usermap_original_uid=$(id -u paperless)' "$s6/init-modify-user/run"; \
    grep -qF 'exec s6-setuidgid paperless granian' "$s6/svc-webserver/run"; \
    ! grep -rqw gosu /etc/s6-overlay /init 2>/dev/null; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --no-install-recommends; \
    apt-get clean; \
    rm -rf /var/lib/apt/lists/*; \
    pyver="$(python3 -c 'import sys; print(f"{sys.version_info[0]}.{sys.version_info[1]}")')"; \
    rm -rf /usr/local/lib/python${pyver}/site-packages/pip /usr/local/lib/python${pyver}/site-packages/pip-*.dist-info \
           /usr/local/bin/pip /usr/local/bin/pip3 /usr/local/bin/pip${pyver} /usr/sbin/gosu; \
    groupmod -g "${PAPERLESS_GID}" paperless; \
    usermod -u "${PAPERLESS_UID}" -g "${PAPERLESS_GID}" paperless; \
    find / -xdev \( -path /proc -o -path /sys \) -prune -o -uid 1000 -exec chown -h "${PAPERLESS_UID}" {} +; \
    find / -xdev \( -path /proc -o -path /sys \) -prune -o -gid 1000 -exec chgrp -h "${PAPERLESS_GID}" {} +; \
    [ -z "$(find / -xdev \( -path /proc -o -path /sys \) -prune -o \( -uid 1000 -o -gid 1000 \) -print -quit)" ]

RUN --mount=type=bind,from=hardening,target=/hardening \
    set -eux; \
    mkdir -p /tmp/floors; \
    python3 -I /hardening/python-floors.py /hardening/python-floors.txt /tmp/floors; \
    if [ -s /tmp/floors/requirements.txt ]; then \
      UV_NO_CACHE=1 uv pip install --system --python /usr/local/bin/python3 --only-binary :all: \
        --exclude-newer "$EXCLUDE_NEWER" \
        -r /tmp/floors/requirements.txt -c /tmp/floors/constraints.txt; \
    fi; \
    uv pip check --system --python /usr/local/bin/python3; \
    rm -rf /tmp/floors; \
    python3 -c 'import nltk, oauthlib, tornado'

LABEL org.opencontainers.image.title="paperless-ngx (hardened)" \
      org.opencontainers.image.version="${HARDENED_VERSION}" \
      org.opencontainers.image.source="${HARDENED_SOURCE}" \
      org.opencontainers.image.description="paperless-ngx ${UPSTREAM_VERSION}: upstream image with current Debian and patched Python packages, no pip/gosu, paperless uid 8000" \
      org.paperless-hardened.upstream-version="${UPSTREAM_VERSION}" \
      org.paperless-hardened.upstream-digest="${UPSTREAM_DIGEST}"

# Upstream documents this check for compose files but doesn't put it in the image. localhost is
# always in ALLOWED_HOSTS (paperless adds it for the health check), and the login page answers
# without a session. Follows GRANIAN_PORT/PAPERLESS_PORT like svc-webserver does.
HEALTHCHECK --interval=30s --timeout=10s --start-period=300s --retries=5 \
  CMD curl -fsS -L --max-time 5 -o /dev/null "http://localhost:${GRANIAN_PORT:-${PAPERLESS_PORT:-8000}}/" || exit 1
