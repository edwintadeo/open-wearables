#!/usr/bin/env bash
# No network or cloud credentials: exercise both traffic modes and refusal paths.
set -euo pipefail
source "$(dirname "$0")/upgrade-common.sh"
test_dir=$(mktemp -d /tmp/ow-mock.XXXXXXXX)
trap 'rm -r "$test_dir"' EXIT
service=open-wearables-frontend
image="example@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
gcloud() {
  case "$1 $2 $3" in
    "builds describe "*)
      jq -nc --arg tag "$mock_tag" --arg digest "$mock_digest" --arg status "$mock_status" \
        '{status:$status,images:[$tag],results:{images:[{name:$tag,digest:$digest}]}}'
      ;;
    "artifacts docker images")
      echo "${mock_registry}"
      ;;
    "run revisions describe")
      case "$4" in
        "$service-live") echo "$live_json" ;;
        "$service-old") echo "$retired_json" ;;
        *) return 1 ;;
      esac
      ;;
    "run services update")
      [[ $4 == "$service" && $5 == "--project=$project" && $8 == "--image=$image" ]] || return 1
      echo "$service-ok"
      ;;
    "run services describe")
      local live="$service-old"
      if [[ -f $test_dir/routed || $mode == latest ]]; then live="$service-ok"; fi
      jq -nc --arg ready "$service-ok" --arg live "$live" --arg image "$image" --arg mode "$mode" '
        {status:{latestReadyRevisionName:$ready,
          latestCreatedRevisionName:(if $mode=="drift" then "concurrent" else $ready end),
          traffic:[{revisionName:$live,percent:100}]},
         spec:{template:{spec:{containers:[{image:$image}]}}}}'
      ;;
    "run services update-traffic")
      [[ "$*" == *"--to-revisions=$service-ok=100"* ]] || return 1
      touch "$test_dir/routed"
      ;;
    "sql backups describe")
      jq -nc --arg status "$backup_status" '{type:"ON_DEMAND",status:$status,instance:"medical-companion-db",endTime:(now|todateiso8601)}'
      ;;
    *)
      echo "Unexpected command: $1 $2 $3" >&2; return 1
      ;;
  esac
}
# Reproduce a service after scaling down/up: ConfigurationsReady may no longer
# have a reason. Require matching evidence on the retired revision in both cases.
fixture=$(jq -nc --arg name "$service" --arg image "$image" '
  {metadata:{name:$name,generation:4},status:{observedGeneration:4,
    conditions:[["Ready","ConfigurationsReady","RoutesReady"][] | {type:.,status:"True"}],
    latestCreatedRevisionName:($name+"-old"), latestReadyRevisionName:($name+"-live"),
    traffic:[{revisionName:($name+"-live"),percent:100}]},
    spec:{template:{spec:{containers:[{image:$image,command:["app"],ports:[{containerPort:8000}]}]}}}}')
live_json=$(jq -c '{metadata:{name:.status.latestReadyRevisionName,annotations:{
    "autoscaling.knative.dev/minScale":"1","run.googleapis.com/cpu-throttling":"false"}},
    spec:.spec.template.spec,status:{imageDigest:.spec.template.spec.containers[0].image}}' <<<"$fixture")
retired_json=$(jq -c '{metadata:{name:.status.latestCreatedRevisionName,labels:{"serving.knative.dev/service":.metadata.name}},
    status:{imageDigest:.spec.template.spec.containers[0].image,conditions:[
      {type:"Active",status:"False",reason:"Retired"},{type:"Ready",status:"True",reason:"Retired"}]}}' <<<"$fixture")
verify_service "$service" "$fixture" app 8000
verify_service "$service" "$(jq '.status.latestCreatedRevisionName=.status.latestReadyRevisionName' <<<"$fixture")" app 8000
fixture=$(jq '.status.conditions[1].reason="Retired"' <<<"$fixture")
verify_service "$service" "$fixture" app 8000
reject_drift() (
  local field=$1 filter=$2 result
  result=$(jq -c "$filter" <<<"${!field}")
  printf -v "$field" '%s' "$result"
  set +e
  (
    set -e
    verify_service "$service" "$fixture" app 8000
  ) 2>/dev/null
  [[ $? != 0 ]] || fail "accepted drift: $field $filter"
)
for change in '.status.conditions[0].status="True"' '.status.conditions[0].reason="Idle"' \
  '.status.conditions[1].status="Unknown"' '.status.conditions=[]' '.metadata.labels={}' \
  '.metadata.name="other"' '.status.imageDigest="other"' '.status.conditions+=.status.conditions'; do
  reject_drift retired_json "$change"
done
for change in '.status.observedGeneration=3' '.status.conditions[1].status="Unknown"' \
  '.status.traffic[0].tag="preview"' '.status.traffic[0].percent=99' \
  '.status.latestCreatedRevisionName="open-wearables-api-new"' '.spec.template.spec.containers[0].image="other"'; do
  reject_drift fixture "$change"
done
reject_drift live_json '.spec.containers[0].env=[{name:"CHANGED"}]'
echo "Revision identity, retirement and drift checks passed."
OW_BUILD_ID=12345678-1234-1234-1234-123456789abc
mock_tag=example:commit
mock_digest=${image#*@}
mock_registry=$mock_digest
mock_status=SUCCESS
[[ $(release_image backend "$mock_tag") == "$image" ]]
if (release_image backend example:other) 2>/dev/null; then exit 1; fi
mock_status=WORKING
if (release_image backend "$mock_tag") 2>/dev/null; then exit 1; fi
mock_status=SUCCESS
mock_registry="sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdee"
if (release_image backend "$mock_tag") 2>/dev/null; then exit 1; fi
unset OW_BUILD_ID
echo "Prebuilt image checks passed."
[[ $(component_tag backend) == "$(git rev-parse HEAD)" ]]
if (OW_BUILD_SHA=bad component_tag backend) 2>/dev/null; then exit 1; fi
bash deploy/gcp/test-paused-revision.sh
mode=latest
update_image "$service" "$image"
test ! -e "$test_dir/routed"
mode=drift
# Do not call these checks in an if condition: it suppresses errexit in functions.
set +e
(
  set -e
  update_image "$service" "$image"
) 2>/dev/null
rc=$?
set -e
[[ $rc -ne 0 && ! -e $test_dir/routed ]]
mode=pinned
update_image "$service" "$image"
test -f "$test_dir/routed"
OW_BACKUP_DIR=$test_dir
OW_BACKUP_ID=1
PGHOST=mock
PGUSER=mock
psql() { echo "$schema"; }
[[ $stage == 4 ]]
for stage in 1 2 3 4; do
  schema=6b11080054a0
  if [[ $stage == 2 ]]; then schema=e9413ac05e3b; fi
  if [[ $stage == 3 ]]; then schema=56739737c41a; fi
  if [[ $stage == 4 ]]; then schema=84d602a53cfe; fi
  (
    cd "$test_dir"
    echo "$schema|1|1|2" >before
    echo test >open_wearables.dump.gpg
    shasum -a 256 open_wearables.dump.gpg before >SHA256SUMS
    shasum -a 256 SHA256SUMS >rehearsal.ok
  )
  backup_status=SUCCESSFUL
  check_backup
  for change in schema=unexpected stage=unknown backup_status=RUNNING; do
    set +e
    (
      set -e
      export "$change"
      check_backup
    ) >/dev/null 2>&1
    rc=$?
    set -e
    [[ $rc -ne 0 ]]
  done
done
echo "Mock traffic and backup gate tests passed."
