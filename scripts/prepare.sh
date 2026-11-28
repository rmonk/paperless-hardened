#!/usr/bin/env bash
# Resolve upstream's published paperless-ngx image for UPSTREAM_VERSION to a digest and write
# build/build-args. The overlay's anchor checks run inside the build (overlay/Dockerfile).
#
# Usage: scripts/prepare.sh [upstream-version]   (default: contents of UPSTREAM_VERSION)
# Needs: curl, jq.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
ref="${1:-$(tr -d '[:space:]' < "$root/UPSTREAM_VERSION")}"
ref="${ref#v}"   # GitHub releases are vX.Y.Z, image tags X.Y.Z
image_repo="${UPSTREAM_IMAGE_REPO:-paperless-ngx/paperless-ngx}"
cooloff_days="${COOLOFF_DAYS:-14}"

rm -rf "$root/build"
mkdir -p "$root/build/src/hardening"
token="$(curl -fsS "https://ghcr.io/token?scope=repository:$image_repo:pull" | jq -r .token)"
digest="$(curl -fsSI -H "Authorization: Bearer $token" \
  -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
  "https://ghcr.io/v2/$image_repo/manifests/$ref" \
  | tr -d '\r' | sed -nE 's/^docker-content-digest: *(sha256:[0-9a-f]{64})$/\1/Ip')"
[ -n "$digest" ] || { echo "prepare: could not resolve ghcr.io/$image_repo:$ref" >&2; exit 1; }
echo "prepare: base ghcr.io/$image_repo:$ref@$digest"

# Python floors resolve only against releases at least $cooloff_days days old.
exclude_newer="$(date -u -d "$cooloff_days days ago" +%Y-%m-%dT%H:%M:%SZ)"

cp "$root/overlay/Dockerfile" "$root/build/src/Dockerfile.hardened"
cp "$root/overlay/python-floors.py" "$root/overlay/python-floors.txt" "$root/build/src/hardening/"
cat > "$root/build/build-args" <<ARGS
UPSTREAM_IMAGE=ghcr.io/$image_repo:$ref@$digest
UPSTREAM_VERSION=$ref
UPSTREAM_DIGEST=$digest
EXCLUDE_NEWER=$exclude_newer
ARGS
echo "prepare: build context ready at $root/build/src"
