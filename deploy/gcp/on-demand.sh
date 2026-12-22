#!/usr/bin/env bash
# Read providers only when asked: keep the worker and beat at zero instances and run a short
# daily job for what they leave behind. No flags: checks only. --apply switches, --restore undoes it.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/upgrade-common.sh"
job=open-wearables-daily
job_uri="https://run.googleapis.com/v2/projects/$project/locations/$region/jobs/$job:run"

# The worker's own identity, network, secrets and image, with another entrypoint. Fails on a
# worker that carries settings this copy would silently drop.
job_manifest() {
  jq -e --arg job "$job" --arg image "$2" '
    .spec.template as $t | $t.spec.containers[0] as $c |
    select(($t.spec.containers | length) == 1 and $c.image == $image) |
    select((($c | keys) - ["name","image","command","args","env","resources","ports","volumeMounts","startupProbe","livenessProbe"]) == []) |
    select((($t.spec | keys) - ["containers","containerConcurrency","timeoutSeconds","serviceAccountName","volumes"]) == []) |
    {apiVersion:"run.googleapis.com/v1", kind:"Job", metadata:{name:$job},
     spec:{template:{
       metadata:{annotations:(($t.metadata.annotations // {}) | with_entries(select(.key |
         IN("run.googleapis.com/cloudsql-instances","run.googleapis.com/network-interfaces",
            "run.googleapis.com/vpc-access-egress","run.googleapis.com/vpc-access-connector",
            "run.googleapis.com/execution-environment"))))},
       spec:{taskCount:1, template:{spec:({
         serviceAccountName:$t.spec.serviceAccountName, maxRetries:0, timeoutSeconds:"1800",
         containers:[({image:$c.image, command:["scripts/start/cloud-run-daily.sh"]}
           + ($c | {env,resources,volumeMounts} | with_entries(select(.value != null))))]}
         + ($t.spec | {volumes} | with_entries(select(.value != null))))}}}}}
  ' <<<"$1" || fail "worker configuration not recognised"
}
replace_job() (
  # It can hold plain configuration values: keep it private and short lived.
  umask 077
  manifest=$(mktemp /tmp/ow-job.XXXXXXXX)
  trap 'rm "$manifest"' EXIT
  job_manifest "$1" "$2" >"$manifest"
  gcloud run jobs replace "$manifest" "${flags[@]}" --format=none
)
instances() {
  describe "$1" | jq -r '.metadata.annotations |
    if .["run.googleapis.com/scalingMode"]=="manual" then .["run.googleapis.com/manualInstanceCount"] else "auto" end'
}
scale() {
  local name=$1 target=$2 seen
  gcloud run services update "$name" "${flags[@]}" --scaling="$target" --format=none
  seen=$(instances "$name")
  [[ $seen == "$target" ]] || fail "$name reports $seen instances instead of $target"
  echo "$name scaling: $seen"
}
scheduler() {
  gcloud scheduler jobs "$@" --project="$project" --location="$region" --quiet
}
confirm() {
  [[ ${OW_APPROVED_SHA:-} == "$(git rev-parse HEAD)" && -z "$(git status --porcelain)" ]] || fail "approve the exact clean commit"
  [[ ${OW_MAINTENANCE:-} == on-demand ]] || fail "switch not confirmed"
}

switch_on() {
  local worker_state image tag digest action=create
  : "${OW_SCHEDULER_SA:?service account that Cloud Scheduler uses to start the daily job}"
  worker_state=$(describe open-wearables-worker)
  image=$(jq -er '.spec.template.spec.containers[0].image' <<<"$api_state")
  tag="$region-docker.pkg.dev/$project/open-wearables/$api:$(component_tag backend)"
  digest=$(gcloud artifacts docker images describe "$tag" --project="$project" --format='value(image_summary.digest)')
  [[ $digest == sha256:* && $image == "${tag%:*}@$digest" ]] || fail "API is not running this commit"
  jq -e 'any(.spec.template.spec.containers[0].env[]; .name=="INLINE_PULL_SYNC" and .value=="true")' \
    <<<"$api_state" >/dev/null || fail "API would still queue requested pulls; deploy it first"

  replace_job "$worker_state" "$image"
  gcloud run jobs get-iam-policy "$job" "${flags[@]}" --format=json |
    jq -e --arg member "serviceAccount:$OW_SCHEDULER_SA" 'any(.bindings[]?;
      .role=="roles/run.invoker" and .condition==null and (.members | index($member)))' >/dev/null ||
    fail "grant roles/run.invoker on the job $job to $OW_SCHEDULER_SA, then run this again"
  # Prove the job while the worker is still there to fall back on.
  gcloud run jobs execute "$job" "${flags[@]}" --wait --format=none || fail "daily job failed; nothing was switched off"
  if scheduler describe "$job" --format=none >/dev/null 2>&1; then action=update; fi
  scheduler "$action" http "$job" --schedule="${OW_DAILY_SCHEDULE:-17 4 * * *}" --time-zone=Europe/Madrid \
    --uri="$job_uri" --http-method=POST --oauth-service-account-email="$OW_SCHEDULER_SA" --format=none
  if [[ $action == update ]]; then scheduler resume "$job" --format=none; fi
  scale open-wearables-beat 0
  scale open-wearables-worker 0
  echo "On demand: requested pulls run in the API; $job runs once a day."
}
switch_off() {
  scale open-wearables-worker auto
  scale open-wearables-beat auto
  scheduler pause "$job" --format=none
  echo "Worker and beat restored; hourly pulls resume."
}

[[ -z ${OW_TESTING:-} ]] || return 0
case "${1:-}" in
  "" | --apply | --restore) ;;
  *) fail "use --apply or --restore" ;;
esac
preflight
case "${1:-}" in
  --apply) confirm; switch_on ;;
  --restore) confirm; switch_off ;;
  *) echo "worker: $(instances open-wearables-worker); beat: $(instances open-wearables-beat). No changes made." ;;
esac
