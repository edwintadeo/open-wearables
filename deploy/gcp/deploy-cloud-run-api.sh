#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/upgrade-common.sh"
preflight
approve "$@"

# Only proceed after the operator has verified a fresh, restorable OW-only backup.
check_backup
if [[ $stage == 2 ]]; then
  bash deploy/gcp/check-backfill.sh
fi
tag=$(component_tag backend)
image="$region-docker.pkg.dev/$project/open-wearables/$api:$tag"
image=$(release_image backend "$image" --tag="$image")
# Recheck after the build, before the first container can migrate the database.
preflight
check_backup
if [[ $stage == 2 ]]; then
  bash deploy/gcp/check-backfill.sh
fi
env_updates="^|^OUTGOING_WEBHOOKS_ENABLED=false|TELEMETRY_ENABLED=false|INLINE_PULL_SYNC=true|PULL_SYNC_LOOKBACK=2d"
if [[ $stage == 2 ]]; then
  current=$(jq -r '[.spec.template.spec.containers[0].env[] | select(.name=="OAUTH_REDIRECT_ALLOWLIST") | .value][0] // ""' <<<"$api_state")
  defaults='openwearables://oauth/callback,santuaricore://dispositivos,santuaricore:///dispositivos,sandtuarihcdiagnostic://dispositivos,sandtuarihcdiagnostic:///dispositivos,sandtuarihcpreview://dispositivos,sandtuarihcpreview:///dispositivos'
  schemes=$(jq -rn --arg all "$defaults,$current" '$all | split(",") | map(select(length>0)) | unique | join(",")')
  [[ "$schemes" != *"|"* ]] || fail "unexpected delimiter in redirect list"
  env_updates="$env_updates|OAUTH_REDIRECT_ALLOWLIST=$schemes"
fi
update_image "$api" "$image" --min-instances=1 --no-cpu-throttling \
  --remove-env-vars=SVIX_ENABLED --update-env-vars="$env_updates"
preflight
