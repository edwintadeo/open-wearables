#!/usr/bin/env bash
# Only disposable containers, no host ports, production settings or cloud credentials.
set -euo pipefail
image=${1:?pass the locally built backend image}
prefix="ow-runtime-$$-$RANDOM"
cleanup() {
  docker rm -f "$prefix-worker" "$prefix-beat" "$prefix-redis" >/dev/null 2>&1 || true
  docker network rm "$prefix" >/dev/null 2>&1 || true
}
docker network create --internal "$prefix" >/dev/null
trap cleanup EXIT
docker run -d --name "$prefix-redis" --network "$prefix" redis:7-alpine >/dev/null
opts=(--network "$prefix" -e REDIS_HOST="$prefix-redis" -e TELEMETRY_ENABLED=false
  -e OUTGOING_WEBHOOKS_ENABLED=false -e SECRET_KEY=test-only-runtime-key-at-least-thirty-two-bytes)
docker run --rm "${opts[@]}" "$image" bash -euc '
  [[ $(id -u) == 10001 && $(id -G) == 10001 && -w $HOME ]]
  for path in /root_project /root_project/app /opt/venv /opt/ow-health; do
    [[ -d $path && ! -w $path ]]
  done
  uv run alembic heads
  uv run python -c "from app.main import api"
  python -c "
import os
from importlib.util import cache_from_source, find_spec
from pathlib import Path
for module in (\"app.main\", \"celery\"):
    cache = Path(cache_from_source(find_spec(module).origin))
    assert cache.is_file() and not os.access(cache, os.W_OK), cache
"
'
for role in worker beat daily; do
  script="scripts/start/cloud-run-$role.sh"
  if rejection=$(docker run --rm --network none --user 0:0 "$image" "$script" 2>&1); then
    echo "Root rejection did not return a failure" >&2
    exit 1
  fi
  [[ $rejection == *"Refusing unexpected Cloud Run identity"* ]]
  [[ $role != daily ]] || continue
  docker run -d --name "$prefix-$role" "${opts[@]}" "$image" "$script" >/dev/null
done
for attempt in {1..30}; do
  if docker logs "$prefix-worker" 2>&1 | grep -q 'ready\.' &&
     docker exec "$prefix-beat" bash -c 'compgen -G "$HOME/celerybeat-schedule*" >/dev/null'; then
    break
  fi
  sleep 1
done
for role in worker beat; do
  name="$prefix-$role"
  docker logs "$name"
  docker exec "$name" python -c '
from pathlib import Path
from urllib.request import urlopen
status = Path("/proc/1/status").read_text().splitlines()
for key in ("Uid:", "Gid:"):
    assert next(line for line in status if line.startswith(key)).split()[1:] == ["10001"] * 4
assert urlopen("http://127.0.0.1:8080/", timeout=3).status == 200
'
done
docker exec "$prefix-beat" bash -c 'compgen -G "$HOME/celerybeat-schedule*"'
docker exec "$prefix-worker" celery -A app.main:celery_app inspect ping --timeout=5
