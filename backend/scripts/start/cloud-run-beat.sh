#!/bin/bash
set -euo pipefail
source scripts/start/cloud-run-runtime.sh beat

exec celery -A app.main:celery_app beat -l info --schedule="$HOME/celerybeat-schedule" --pidfile=
