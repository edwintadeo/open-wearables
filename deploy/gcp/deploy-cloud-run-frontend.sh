#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/upgrade-common.sh"
preflight
approve "$@"

[[ $stage == 2 ]] || fail "do not replace the portal during stage 1"
image="$region-docker.pkg.dev/$project/open-wearables/$frontend:$(git rev-parse HEAD)"
submit_tracked frontend \
  --config=deploy/gcp/cloudbuild-frontend.yaml --substitutions="_IMAGE=$image"
digest=$(gcloud artifacts docker images describe "$image" --project="$project" \
  --format='value(image_summary.digest)')
[[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || fail "build digest not found"
preflight
update_image "$frontend" "${image%:*}@$digest"
preflight
