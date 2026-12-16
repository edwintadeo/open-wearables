#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/upgrade-common.sh"
source deploy/gcp/paused-revision.sh
image="example@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
state=$(jq -nc --arg image "$image" '{
  metadata:{name:"api",uid:"one",generation:8,annotations:{
    "run.googleapis.com/scalingMode":"manual","run.googleapis.com/manualInstanceCount":"0"}},
  spec:{template:{metadata:{labels:{"client.knative.dev/nonce":"x"}},spec:{containers:[{image:$image}]}}},
  status:{observedGeneration:8,latestReadyRevisionName:"api-old",latestCreatedRevisionName:"api-new",
    traffic:[{revisionName:"api-old",percent:100}],
    conditions:[["Ready","ConfigurationsReady","RoutesReady"][]|{type:.,status:"True"}]}}')
candidate=$(jq -nc --arg image "$image" '{
  metadata:{name:"api-new",labels:{"serving.knative.dev/service":"api",
    "serving.knative.dev/serviceUid":"one","client.knative.dev/nonce":"x"}},
  spec:{containers:[{image:$image}]},
  status:{imageDigest:$image,conditions:[{type:"Active",status:"False",reason:"Retired"},
    {type:"Ready",status:"True",reason:"Retired"},{type:"ContainerReady",status:"True"}]}}')
verify_paused_candidate "$state" "$candidate" "$image" api-new api-old
for change in '.metadata.uid="two"' '.metadata.generation=9' '.metadata.annotations={}' \
  '.status.traffic[0].tag="test"' '.status.latestCreatedRevisionName="api-other"'; do
  if (verify_paused_candidate "$(jq "$change" <<<"$state")" "$candidate" "$image" api-new api-old) 2>/dev/null; then
    fail "accepted service drift: $change"
  fi
done
for change in '.metadata.name="api-other"' '.metadata.labels["client.knative.dev/nonce"]="x2"' \
  '.status.conditions[0].status="True"' '.status.conditions[2].status="Unknown"' \
  '.spec.containers[0].command=["different"]' '.status.imageDigest="wrong"'; do
  if (verify_paused_candidate "$state" "$(jq "$change" <<<"$candidate")" "$image" api-new api-old) 2>/dev/null; then
    fail "accepted candidate drift: $change"
  fi
done
gcloud() {
  case "$1 $2 $3" in
    "run services update")
      touch "$mock/created"
      echo "api-new" ;;
    "run revisions describe") echo "$revision_json" ;;
    "run services update-traffic")
      [[ $4 == api && $* == *"--to-revisions=api-new=100"* ]] || exit 1
      touch "$mock/routed" ;;
    *) exit 1 ;;
  esac
}
mock=$(mktemp -d /tmp/ow-route.XXXXXXXX)
trap 'rm -r "$mock"' EXIT
revision_json=$candidate
fixture=$(jq '.status.latestCreatedRevisionName="api-old"' <<<"$state")
describe() {
  if [[ -f $mock/routed ]]; then
    jq '.status.traffic[0].revisionName="api-new"' <<<"$new_state"
  elif [[ -f $mock/created ]]; then
    echo "$new_state"
  else
    echo "$fixture"
  fi
}
new_state=$state
update_image api "$image"
test -f "$mock/routed"
echo "Paused revision tests passed."
