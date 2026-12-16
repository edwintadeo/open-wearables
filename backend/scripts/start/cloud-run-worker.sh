#!/bin/bash
set -euo pipefail
source scripts/start/cloud-run-runtime.sh worker

exec celery -A app.main:celery_app worker --loglevel=info --pool=threads -Q default,sdk_sync,garmin_sync,webhook_sync
