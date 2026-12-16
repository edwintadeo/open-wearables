# Sourced by the three upgrade entry points. Never create a service or change IAM.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT_DIR"
source deploy/gcp/paused-revision.sh
project=app-seguimiento-nutricion
region=europe-west1
flags=(--project="$project" --region="$region" --quiet)
api=open-wearables-api
frontend=open-wearables-frontend
stage=1
if [[ -f backend/migrations/versions/2026_12_04_1200-020b44b2a5a2_series_sample_drop_is_daily_total.py ]]; then
  stage=2
fi
if [[ -f backend/migrations/versions/2026_12_16_1900-84d602a53cfe_activity_sync_state.py ]]; then
  stage=3
fi
if [[ -f backend/scripts/start/cloud-run-runtime.sh ]]; then
  stage=4
fi
fail() {
  echo "STOP: $*" >&2; exit 1
}
describe() { gcloud run services describe "$1" "${flags[@]}" --format=json; }
public_access() {
  gcloud run services get-iam-policy "$1" "${flags[@]}" --format=json |
    jq -er 'select(.etag!=null) | [.bindings[]? | select(.role=="roles/run.invoker" and .condition==null) | .members[]] | index("allUsers") != null | tostring'
}
revision() { jq -er '.status.latestReadyRevisionName'; }
verify_service() {
  local name=$1 state=$2 command=$3 port=$4
  jq -e --arg name "$name" --arg command "$command" --argjson port "$port" '
    . as $svc | .metadata.name == $name and .metadata.generation != null and
    .metadata.generation == .status.observedGeneration and
    all(["Ready","ConfigurationsReady","RoutesReady"][]; . as $type |
      $svc.status.conditions | map(select(.type==$type)) | map(.status) == ["True"]) and
    (.status.latestReadyRevisionName | startswith($name+"-")) and
    (.status.latestCreatedRevisionName | startswith($name+"-")) and
    (.metadata.annotations["run.googleapis.com/invoker-iam-disabled"] != "true") and
    (.status.traffic | length == 1) and .status.traffic[0].percent == 100 and
    .status.traffic[0].revisionName == .status.latestReadyRevisionName and
    .status.traffic[0].tag == null and
    (.spec.template.spec.containers | length == 1) and
    (.spec.template.spec.containers[0] |
      (.command // []) == (if $command=="" then [] else [$command] end) and
      .ports[0].containerPort == $port)
  ' <<<"$state" >/dev/null || fail "unexpected revision, traffic, port or command: $name"
  local live latest retired
  live=$(gcloud run revisions describe "$(revision <<<"$state")" "${flags[@]}" --format=json)
  latest=$(jq -er '.status.latestCreatedRevisionName' <<<"$state")
  if [[ $latest != "$(revision <<<"$state")" ]]; then
    # Scaling may clear the service-level Retired reason. Never infer retirement
    # from missing traffic: verify the exact revision and its immutable image.
    retired=$(gcloud run revisions describe "$latest" "${flags[@]}" --format=json) ||
      fail "cannot inspect latest revision: $name"
    printf '%s\n%s\n%s\n' "$state" "$live" "$retired" | jq -es --arg name "$name" '
      . as [$svc,$live,$retired] |
      ($live.status.imageDigest | test("@sha256:[0-9a-f]{64}$")) and
      $retired.metadata.name == $svc.status.latestCreatedRevisionName and
      $retired.metadata.labels["serving.knative.dev/service"] == $name and
      $retired.status.imageDigest == $live.status.imageDigest and
      $svc.spec.template.spec.containers[0].image == $live.status.imageDigest and
      ([$retired.status.conditions[] | select(.type=="Active") | [.status,.reason]] == [["False","Retired"]]) and
      ([$retired.status.conditions[] | select(.type=="Ready") | [.status,.reason]] == [["True","Retired"]])
    ' >/dev/null || fail "unverified or concurrent revision: $name"
  fi
  # A retired, unserved template can have different CPU and minimum instances.
  # Fail on other configuration drift instead of copying the retired revision.
  printf '%s\n%s\n' "$state" "$live" | jq -es --arg name "$name" '
    def runtime:
      {spec:(.spec | del(.containers[0].name,.containers[0].image)),
       network:((.metadata.annotations["run.googleapis.com/network-interfaces"] // "[]") | fromjson),
       egress:.metadata.annotations["run.googleapis.com/vpc-access-egress"],
       sql:.metadata.annotations["run.googleapis.com/cloudsql-instances"],
       max:.metadata.annotations["autoscaling.knative.dev/maxScale"]};
    (.[0].spec.template | runtime) == (.[1] | runtime) and
    (.[1].metadata.name == .[0].status.traffic[0].revisionName) and
    ($name=="open-wearables-frontend" or
      (.[1].metadata.annotations["autoscaling.knative.dev/minScale"]=="1" and
       .[1].metadata.annotations["run.googleapis.com/cpu-throttling"]=="false"))
  ' >/dev/null || fail "live configuration differs: $name"
}
preflight() {
  local role state
  api_state=$(describe "$api")
  portal_state=$(describe "$frontend")
  verify_service "$api" "$api_state" scripts/start/app.sh 8000
  verify_service "$frontend" "$portal_state" "" 3000
  api_url=$(jq -er '.status.url' <<<"$api_state")
  portal_url=$(jq -er '.status.url' <<<"$portal_state")
  jq -e --arg api "$api_url" --arg portal "$portal_url" '
    (.spec.template.spec.containers[0].env | map({key:.name,value:.value}) | from_entries) as $e |
    ($e.API_BASE_URL == $api) and ($e.FRONTEND_URL == $portal) and
    ($e.CORS_ALLOW_ALL == "false") and
    (($e.CORS_ORIGINS | fromjson) | contains(["https://sandtuari.fit","https://wearables.sandtuari.fit",$portal]))
  ' <<<"$api_state" >/dev/null || fail "OAuth callback or CORS drift; verify provider registrations"
  jq -e --arg api "$api_url" 'any(.spec.template.spec.containers[0].env[]; .name=="VITE_API_URL" and .value==$api)' \
    <<<"$portal_state" >/dev/null || fail "portal points at another API"
  [[ $(public_access "$api") == true && $(public_access "$frontend") == true ]] || fail "public callback/portal policy changed"
  for role in worker beat; do
    state=$(describe "open-wearables-$role")
    verify_service "open-wearables-$role" "$state" "scripts/start/cloud-run-$role.sh" 8080
    [[ $(public_access "open-wearables-$role") == false ]] || fail "background service unexpectedly public"
  done
  echo "Stage $stage: current routing, OAuth, CORS and access policy verified."
}
# Even a revision receiving zero HTTP traffic runs startup migrations.
approve() {
  [[ ${1:-} == --apply ]] || {
    echo "Preflight only. No changes made."; exit 0
  }
  [[ ${OW_APPROVED_SHA:-} == "$(git rev-parse HEAD)" && -z "$(git status --porcelain)" ]] || fail "approve the exact clean commit"
  [[ ${OW_MAINTENANCE:-} == "stage-$stage" ]] || fail "maintenance window not confirmed"
}
submit_tracked() (
  local component=$1 archive
  shift
  archive=$(mktemp -d /tmp/ow-build.XXXXXXXX)
  trap 'rm -r "$archive"' EXIT
  # Never include local .env, virtualenvs or untracked provider data.
  git archive "HEAD:$component" | tar -xf - -C "$archive"
  gcloud builds submit "$archive" --project="$project" "$@"
)
# A deployment-only follow-up need not rebuild unchanged component trees.
component_tag() {
  local component=$1 head ref
  head=$(git rev-parse HEAD) || fail "cannot resolve HEAD"
  ref=${OW_BUILD_SHA:-$head}
  if [[ $ref != "$head" ]]; then
    [[ -n ${OW_BUILD_ID:-} && $ref =~ ^[0-9a-f]{40}$ ]] &&
      git merge-base --is-ancestor "$ref" "$head" &&
      git diff --quiet "$ref" "$head" -- "$component" deploy/gcp/cloudbuild-frontend.yaml ||
        fail "build source differs from approved commit"
  fi
  echo "$ref"
}
# Build before the outage when possible. Reject retagged or unrelated builds.
release_image() {
  local component=$1 image=$2 build=${OW_BUILD_ID:-} digest built
  shift 2
  if [[ -z $build ]]; then
    submit_tracked "$component" "$@" >&2 || fail "build failed"
  else
    [[ $build =~ ^[0-9a-f-]{36}$ ]] || fail "invalid build ID"
    built=$(gcloud builds describe "$build" --project="$project" --format=json |
      jq -er --arg image "$image" 'select(.status=="SUCCESS" and .images==[$image]) |
        [.results.images[] | select(.name==$image)] | select(length==1) | .[0].digest') ||
      fail "no successful build for this commit"
  fi
  digest=$(gcloud artifacts docker images describe "$image" --project="$project" \
    --format='value(image_summary.digest)') || fail "image unavailable"
  [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || fail "build digest not found"
  [[ -z $build || $built == "$digest" ]] || fail "registry tag changed since build"
  echo "${image%:*}@$digest"
}
check_backup() {
  : "${OW_BACKUP_DIR:?path to the encrypted OW snapshot and successful restore receipt}"
  : "${OW_BACKUP_ID:?Cloud SQL on-demand backup ID for the current stage}"
  : "${PGHOST:?set the verified Cloud SQL proxy socket}"
  : "${PGUSER:?set the database user}"
  [[ $OW_BACKUP_DIR == /* && $OW_BACKUP_ID =~ ^[0-9]+$ ]] || fail "invalid backup reference"
  (
    cd "$OW_BACKUP_DIR"
    shasum -a 256 -c SHA256SUMS
    shasum -a 256 -c rehearsal.ok
    [[ -z $(find before -mmin +120 -print) ]] || fail "logical snapshot older than two hours"
    local expected
    case "$stage" in
      1) expected=6b11080054a0 ;;
      2) expected=e9413ac05e3b ;;
      3) expected=56739737c41a ;;
      4) expected=84d602a53cfe ;;
      *) fail "unknown migration stage" ;;
    esac
    [[ $(cut -d'|' -f1 before) == "$expected" ]] || fail "snapshot does not match the starting schema"
    [[ $(psql -X -w -qAt -v ON_ERROR_STOP=1 -d open_wearables -c 'SELECT version_num FROM public.alembic_version') == "$expected" ]] ||
      fail "production schema changed"
  )
  gcloud sql backups describe "$OW_BACKUP_ID" --instance medical-companion-db --project="$project" --format=json |
    jq -e '(.endTime | sub("\\.[0-9]+Z$";"Z") | fromdateiso8601) as $t |
      .type=="ON_DEMAND" and .status=="SUCCESSFUL" and .instance=="medical-companion-db" and
      $t <= now and $t > now-7200' >/dev/null || fail "recent successful on-demand backup required"
}
# The existing services are pinned. Promote only the revision we just created.
update_image() {
  local name=$1 image=$2 ready state
  shift 2
  if [[ $name != "$frontend" ]]; then
    update_paused_image "$name" "$image" "$@"
    return
  fi
  ready=$(gcloud run services update "$name" "${flags[@]}" --image="$image" "$@" \
    --format='value(status.latestReadyRevisionName)')
  [[ "$ready" == "$name"-* ]] || fail "missing revision for $name"
  state=$(describe "$name")
  [[ $(revision <<<"$state") == "$ready" ]] || fail "concurrent revision for $name"
  [[ $(jq -er '.status.latestCreatedRevisionName' <<<"$state") == "$ready" ]] || fail "revision not ready: $name"
  jq -e --arg image "$image" '.spec.template.spec.containers[0].image==$image' <<<"$state" >/dev/null ||
    fail "image mismatch for $name"
  if ! jq -e --arg rev "$ready" '.status.traffic | length==1 and .[0].revisionName==$rev and .[0].percent==100' <<<"$state" >/dev/null; then
    gcloud run services update-traffic "$name" "${flags[@]}" --to-revisions="$ready=100" --format=none
  fi
  describe "$name" | jq -e --arg rev "$ready" '.status.traffic | length==1 and .[0].revisionName==$rev and .[0].percent==100' \
    >/dev/null || fail "traffic not promoted for $name"
  echo "$name serving $ready"
}
