#!/usr/bin/env bash
# Start the image with Redis 7 and SQLite the way futomaki runs it (started as root, s6 drops to
# `paperless`, PAPERLESS_URL set to a public name, data and media volumes), then check:
#   - the paperless processes run as uid 8000, nothing owned by uid 1000 is left in the image
#   - pip and gosu are gone, the raised Python packages are in place, deps are consistent
#   - the API reports the expected version; the admin created from env can log in
#   - an uploaded image is consumed by the worker: OCR finds its text, thumbnail and download work
#   - a recreate with the same volumes keeps the document; the image's health check passes
#   - volumes left owned by 1000:1000 (an upstream install) are chowned to 8000 on start
#   - it also starts as a non-root user (8000:8000) with no capabilities, on fresh volumes
#
# Usage: scripts/smoke-test.sh <image>      (DOCKER=podman to use podman; needs curl + jq)
set -euo pipefail
trap 'echo "smoke: FAIL command failed at line $LINENO: $BASH_COMMAND" >&2' ERR

image="${1:?usage: smoke-test.sh <image>}"
docker="${DOCKER:-docker}"
root="$(cd "$(dirname "$0")/.." && pwd)"
want_version="$(tr -d '[:space:]' < "$root/UPSTREAM_VERSION")"; want_version="${want_version#v}"
redis_image="${SMOKE_REDIS_IMAGE:-docker.io/library/redis:7}"
name="paperless-smoke-$$"
net="$name-net"
port="${SMOKE_PORT:-18000}"
base="http://localhost:$port"
user=smokeadmin
pass="Smoke-pass-$RANDOM-$RANDOM"
secret="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
work="$(mktemp -d)"

cleanup() {
  rc=$?
  if [ $rc -ne 0 ]; then echo "--- paperless logs ---"; $docker logs --tail 80 "$name" 2>&1 || true; fi
  $docker rm -f "$name" "$name-redis" >/dev/null 2>&1 || true
  $docker volume rm -f "$name-data" "$name-media" "$name-nr-data" "$name-nr-media" >/dev/null 2>&1 || true
  $docker network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$work"
  exit $rc
}
trap cleanup EXIT

fail() { echo "smoke: FAIL $*"; exit 1; }
api() {  # api <path> [curl args...] -> body; fails on HTTP >= 400
  local p="$1"; shift
  curl -fsS -u "$user:$pass" -H 'Accept: application/json; version=9' "$@" "$base/api$p"
}

$docker network create "$net" >/dev/null
$docker run -d --name "$name-redis" --network "$net" --network-alias broker "$redis_image" >/dev/null

start() {  # start <volume prefix> [docker run args...]
  local vols="$1"; shift
  $docker run -d --name "$name" --network "$net" -p "127.0.0.1:$port:8000" "$@" \
    -v "$vols-data:/usr/src/paperless/data" -v "$vols-media:/usr/src/paperless/media" \
    -e PAPERLESS_REDIS=redis://broker:6379 -e PAPERLESS_URL=https://paperless.example.test \
    -e PAPERLESS_SECRET_KEY="$secret" -e PAPERLESS_ADMIN_USER="$user" -e PAPERLESS_ADMIN_PASSWORD="$pass" \
    "$image" >/dev/null
  echo "smoke: waiting for paperless"
  for _ in $(seq 150); do
    curl -fsS -o /dev/null "$base/accounts/login/" 2>/dev/null && return 0
    $docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null | grep -q true || fail "container exited"
    sleep 2
  done
  fail "paperless did not answer /accounts/login/"
}
stop() {
  $docker stop -t 30 "$name" >/dev/null
  $docker rm "$name" >/dev/null
}

# --- volumes as an upstream install leaves them (owned by 1000:1000) -------------------
$docker run --rm -v "$name-data:/d" -v "$name-media:/m" --entrypoint sh "$image" \
  -c 'mkdir -p /d/index /m/documents/originals && touch /d/old-file /m/documents/originals/old.pdf && chown -R 1000:1000 /d /m'

start "$name"

# --- image contents and users -----------------------------------------------------------
pids="$($docker exec "$name" sh -c 'for p in /proc/[0-9]*; do c="$(tr "\0" " " < $p/cmdline 2>/dev/null)"; case "$c" in *granian*|*celery*) echo "$(stat -c %u $p) $c";; esac; done' | grep -v 'for p in /proc')"
[ -n "$pids" ] || fail "no granian/celery processes found"
if grep -qv '^8000 ' <<<"$pids"; then grep -v '^8000 ' <<<"$pids" | head -3; fail "paperless processes not running as uid 8000"; fi
grep -q celery <<<"$pids" || fail "no celery worker running"
[ "$($docker exec "$name" id -u paperless):$($docker exec "$name" id -g paperless)" = 8000:8000 ] || fail "paperless user is not 8000:8000"
$docker exec "$name" sh -c 'command -v pip || command -v pip3 || command -v gosu || python3 -m pip --version' >/dev/null 2>&1 \
  && fail "pip or gosu is still in the image"
$docker exec "$name" python3 -c '
from importlib.metadata import version as v
from packaging.version import Version as V
floors = {"nltk": "3.10.4", "oauthlib": "4.0.1", "tornado": "6.6.1"}
bad = [f"{p} {v(p)}" for p, m in floors.items() if V(v(p)) < V(m)]
assert not bad, bad
import nltk, oauthlib, tornado' || fail "raised Python packages missing"
$docker exec "$name" uv pip check --system --python /usr/local/bin/python3 >/dev/null || fail "uv pip check"
echo "smoke: processes uid 8000, no pip/gosu, Python floors in place, deps consistent"

# Volumes that belonged to uid 1000 were moved over by init-folders.
left="$($docker exec "$name" find /usr/src/paperless/data /usr/src/paperless/media \( -uid 1000 -o -gid 1000 \) -print)"
[ -z "$left" ] || { echo "$left" | head -5; fail "files still owned by uid/gid 1000 in the volumes"; }
echo "smoke: volumes owned by 1000 were chowned to 8000"

# --- API, login, version -----------------------------------------------------------------
headers="$(curl -fsS -o /dev/null -D - -u "$user:$pass" "$base/api/documents/")" || fail "admin login via API"
version="$(tr -d '\r' <<<"$headers" | sed -nE 's/^x-version: *//Ip')"
[ "$version" = "$want_version" ] || fail "API reports version '$version', expected $want_version"
echo "smoke: admin login works, paperless $version"

# --- consume a document (worker, OCR, thumbnail) -----------------------------------------
$docker exec "$name" python3 -c '
from PIL import Image, ImageDraw, ImageFont
img = Image.new("RGB", (1700, 500), "white")
d = ImageDraw.Draw(img)
f = ImageFont.load_default(size=72)
d.text((80, 120), "Paperless smoke test", fill="black", font=f)
d.text((80, 260), "Invoice number 4711", fill="black", font=f)
img.save("/tmp/smoke.png", dpi=(300, 300))'
$docker cp "$name:/tmp/smoke.png" "$work/smoke.png"
task="$(api /documents/post_document/ -F "document=@$work/smoke.png;type=image/png" -F title=smoke-doc | tr -d '"')"
[ -n "$task" ] || fail "upload returned no task id"
doc=""
for _ in $(seq 90); do
  t="$(api "/tasks/?task_id=$task" | jq -c '.[0] // {}')"
  case "$(jq -r '.status // ""' <<<"$t")" in
    SUCCESS) doc="$(jq -r '.related_document' <<<"$t")"; break ;;
    FAILURE) fail "consume task failed: $(jq -r '.result' <<<"$t")" ;;
  esac
  sleep 2
done
[ -n "$doc" ] && [ "$doc" != null ] || fail "document was not consumed in time"
api "/documents/$doc/" | jq -r .content | grep -qi 'smoke' || fail "OCR text not found in document $doc"
api "/documents/$doc/" | jq -r .content | grep -q '4711' || fail "OCR text not found in document $doc"
api "/documents/$doc/thumb/" -o /dev/null || fail "thumbnail not served"
api "/documents/$doc/download/" -o /dev/null || fail "download not served"
echo "smoke: upload consumed by the worker, OCR text found, thumbnail and download served"

# --- recreate keeps the document; health check -------------------------------------------
stop
start "$name"
api "/documents/$doc/" | jq -e '.title == "smoke-doc"' >/dev/null || fail "document missing after recreate"
echo "smoke: recreate keeps the document"

# The image's HEALTHCHECK must exist and pass. (podman keeps it only in Docker-format images:
# build with `--format docker`; CI pushes Docker v2 manifests for the same reason.)
hc="$($docker image inspect --format '{{json .Config.Healthcheck}}' "$image" \
  | jq -r '.Test // empty | if .[0] == "CMD-SHELL" then ["sh", "-c", .[1]] else .[1:] end | @sh')"
[ -n "$hc" ] || fail "the image has no health check"
eval "$docker exec \"$name\" $hc" >/dev/null || fail "the image's health check fails"
echo "smoke: image health check passes"

logs="$($docker logs "$name" 2>&1)"
if grep -qiE 'permission denied|read-only file system|Traceback' <<<"$logs"; then
  grep -iE 'permission denied|read-only file system|Traceback' <<<"$logs" | head -5
  fail "error in logs"
fi
stop

# --- non-root, no capabilities, fresh volumes --------------------------------------------
$docker run --rm -v "$name-nr-data:/d" -v "$name-nr-media:/m" --entrypoint sh "$image" -c 'chown 8000:8000 /d /m'
start "$name-nr" --user 8000:8000 --cap-drop ALL --security-opt no-new-privileges
uid="$($docker exec "$name" sh -c 'stat -c %u /proc/1')"
[ "$uid" = 8000 ] || fail "non-root start runs as uid $uid"
curl -fsS -o /dev/null -u "$user:$pass" "$base/api/documents/" || fail "non-root: admin login via API"
if $docker logs "$name" 2>&1 | grep -qiE 'permission denied|Traceback'; then
  $docker logs "$name" 2>&1 | grep -iE 'permission denied|Traceback' | head -5
  fail "non-root: error in logs"
fi
echo "smoke: starts as 8000:8000 with no capabilities"

echo "smoke: PASS"
