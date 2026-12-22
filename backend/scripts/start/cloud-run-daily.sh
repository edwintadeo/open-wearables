#!/bin/bash
# A Cloud Run job for deployments that keep the worker and beat at zero instances.
set -euo pipefail
source scripts/start/cloud-run-runtime.sh daily

queues=default,sdk_sync,garmin_sync,webhook_sync
celery -A app.main:celery_app worker --loglevel=info --pool=threads -n daily@%h -Q "$queues" &
worker=$!
# A warm shutdown finishes running tasks and hands the rest back to Redis.
trap 'kill -TERM "$worker" 2>/dev/null || true; wait "$worker" || true; kill "$HEALTH_PID" 2>/dev/null || true' EXIT
trap 'exit 143' TERM INT

python -m scripts.run_queued_work "$queues" &
wait $!
