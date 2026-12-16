#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/upgrade-common.sh"
preflight
approve "$@"

# Pin both processes to the already-promoted API digest, not a mutable tag.
image=$(jq -er '.spec.template.spec.containers[0].image' <<<"$api_state")
[[ $image =~ @sha256:[0-9a-f]{64}$ ]] || fail "API is not pinned to a digest"
source_sha=$(component_tag backend)
tag="$region-docker.pkg.dev/$project/open-wearables/$api:$source_sha"
digest=$(gcloud artifacts docker images describe "$tag" --project="$project" \
  --format='value(image_summary.digest)')
[[ "$image" == "${tag%:*}@$digest" ]] || fail "API is not running this commit"
for role in worker beat; do
  update_image "open-wearables-$role" "$image" --min-instances=1 --no-cpu-throttling \
    --remove-env-vars=SVIX_ENABLED --update-env-vars=OUTGOING_WEBHOOKS_ENABLED=false,TELEMETRY_ENABLED=false
done
preflight
