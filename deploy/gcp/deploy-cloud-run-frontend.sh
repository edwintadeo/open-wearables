#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/upgrade-common.sh"
preflight
approve "$@"

[[ $stage == 2 ]] || fail "do not replace the portal during stage 1"
source_sha=$(component_tag frontend)
image="$region-docker.pkg.dev/$project/open-wearables/$frontend:$source_sha"
image=$(release_image frontend "$image" \
  --config=deploy/gcp/cloudbuild-frontend.yaml --substitutions="_IMAGE=$image")
preflight
update_image "$frontend" "$image"
preflight
