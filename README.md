# paperless-hardened

Takes upstream's published [paperless-ngx](https://github.com/paperless-ngx/paperless-ngx) image
(`ghcr.io/paperless-ngx/paperless-ngx`) for a release, pinned by digest, applies current Debian updates, raises
vulnerable Python packages to fixed versions, removes pip and gosu, and moves the `paperless` user off uid 1000. Each
build is gated on a Trivy scan and a smoke test, and the result is published to `ghcr.io/rmonk/paperless-ngx`.
paperless itself is upstream's, file for file.

At 3.5.1 (tested 2026-11-28, Trivy 0.76.2): fixable findings went from 9 critical / 197 high / 140 medium / 15 low
(MariaDB and PostgreSQL client libraries, Kerberos, apt, gpgme, zstd; nltk, oauthlib, tornado; pip's vendored
msgpack, setuptools and urllib3) to **0**. What remains (5 critical, 223 high) is in Debian 13 packages with no fix
released yet.

## What gets changed

| | Upstream image | Hardened |
|---|---|---|
| Debian packages | as built | `apt-get upgrade`, rebuilt weekly |
| Python packages | upstream's lock | the floors in `overlay/python-floors.txt` (nltk, oauthlib, tornado) raised with the image's own uv, binary wheels only, releases at least 14 days old; everything else frozen at upstream's versions |
| pip | system pip with vendored msgpack/setuptools/urllib3 | removed (paperless installs with uv and never runs pip) |
| gosu | present, unused | removed (the s6 services drop privileges with `s6-setuidgid`) |
| `paperless` user | uid/gid 1000 | uid/gid **8000** |
| Health check | none | `curl` on `http://localhost:$PORT/` (paperless always allows `localhost` for this) |

s6-overlay init and services, ENV, VOLUMEs, `USERMAP_UID`/`USERMAP_GID` and the non-root mode work as upstream. The
build fails if upstream's anchors change: Debian major version, paperless version, `paperless` at 1000:1000 before the
move, `init-folders` chowning volumes to `paperless` by name, `init-modify-user`, and `svc-webserver` dropping to
`paperless` with `s6-setuidgid`.

## Running it

Drop-in for upstream's compose file:

```yaml
image: ghcr.io/rmonk/paperless-ngx:latest-hardened
```

Started as root (upstream's default), `init-folders` chowns the data, media, consume and export directories to
`paperless` on every start, so volumes from an upstream install (owned by 1000) move to 8000 by themselves on the
first start. To go back to the upstream image, `chown -R 1000:1000` the volumes (or let upstream's `init-folders` do
it the same way).

It also runs non-root with no capabilities (`user: "8000:8000"`, `cap_drop: [ALL]`,
`security_opt: [no-new-privileges:true]`). The volumes must be owned by 8000 first, because the root-only chown
doesn't run then.

## Tags

- `latest-hardened`: newest successful build of the current `UPSTREAM_VERSION`
- `<upstream>-hardened`, e.g. `3.5.1-hardened`
- `<upstream>-hardened-<YYYYMMDD>`: immutable, use this to pin or roll back

amd64 only.

## Automation

- `build.yml`: runs on push/PR, manually, and weekly (Mon 07:23 UTC). It runs prepare (resolves the upstream image's
  digest), then build, then the Trivy gate (fixable CRITICAL/HIGH fail the build; exceptions go in
  `.trivyignore.yaml`, scoped to a package URL with a reason and an expiry date), then the smoke test, then pushes
  Docker v2 manifests (podman ignores HEALTHCHECK in OCI images) on main only. If the `HC_PING_URL` secret is set, a
  successful run pings it.
- `watch-upstream.yml`: runs daily. When a newer version tag appears on ghcr.io, it opens a PR that bumps
  `UPSTREAM_VERSION` and dispatches the build on that branch. Merge it when it is green. When the build log says a
  Python floor is a no-op, upstream caught up: delete that line.

## Smoke test

`scripts/smoke-test.sh` starts the image with Redis 7 and SQLite the way futomaki runs it (root start,
`PAPERLESS_URL` set, data and media volumes), and checks:
- granian and celery run as uid 8000; pip and gosu are gone; the Python floors are in place and `uv pip check` passes
- volumes pre-seeded as 1000:1000 (an upstream install) end up owned by 8000
- the admin created from `PAPERLESS_ADMIN_USER` logs in to the API, and the API reports the expected version
- an uploaded PNG is consumed by the worker, OCR finds its text, and the thumbnail and download are served
- a recreate with the same volumes keeps the document; the image's health check passes; no permission errors or
  tracebacks in the logs
- the image also starts as `8000:8000` with no capabilities and `no-new-privileges`, on fresh volumes

## Local build

```bash
scripts/prepare.sh
podman build --format docker -f build/src/Dockerfile.hardened $(sed 's/^/--build-arg /' build/build-args) \
  -t paperless-ngx:hardened build/src      # --format docker: OCI images drop HEALTHCHECK
DOCKER=podman scripts/smoke-test.sh paperless-ngx:hardened
```
