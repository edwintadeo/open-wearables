#!/usr/bin/env bash
# No network or cloud credentials: the order of the switch and every reason to refuse it.
set -euo pipefail
OW_TESTING=1
source "$(dirname "$0")/on-demand.sh"
test_dir=$(mktemp -d /tmp/ow-mock.XXXXXXXX)
trap 'rm -r "$test_dir"' EXIT
OW_SCHEDULER_SA=scheduler@example.iam.gserviceaccount.com
digest="sha256:$(printf 'a%.0s' {1..64})"
image="$region-docker.pkg.dev/$project/open-wearables/$api@$digest"
service=$(jq -nc --arg image "$image" '{metadata:{annotations:{}},spec:{template:{
  metadata:{annotations:{"run.googleapis.com/cloudsql-instances":"p:r:db","autoscaling.knative.dev/minScale":"1"}},
  spec:{containerConcurrency:80,timeoutSeconds:300,serviceAccountName:"ow@example",
    volumes:[{name:"sql"}],containers:[{name:"ow",image:$image,ports:[{containerPort:8080}],
      command:["scripts/start/cloud-run-worker.sh"],resources:{limits:{cpu:"1",memory:"1Gi"}},
      env:[{name:"INLINE_PULL_SYNC",value:"true"},{name:"KEY",valueFrom:{secretKeyRef:{name:"s",key:"latest"}}}]}]}}}}')
gcloud() {
  echo "$*" >>"$run/calls"
  case "$1 $2 $3" in
    "run services describe")
      jq -c --arg n "$(cat "$run/$4" 2>/dev/null || echo auto)" 'if $n=="auto" then . else .metadata.annotations=
        {"run.googleapis.com/scalingMode":"manual","run.googleapis.com/manualInstanceCount":$n} end' <<<"$service" ;;
    "run services update")
      [[ $scaling == works ]] || return 0
      sed 's/.*--scaling=\([a-z0-9]*\).*/\1/' <<<"$*" >"$run/$4" ;;
    "artifacts docker images") echo "$registry" ;;
    "run jobs replace") cp "$4" "$run/manifest"; echo "$4" >"$run/manifest-path" ;;
    "run jobs get-iam-policy") jq -nc --arg m "serviceAccount:$invoker" '{bindings:[{role:"roles/run.invoker",members:[$m]}]}' ;;
    "run jobs execute") [[ $job_result == ok ]] ;;
    "scheduler jobs describe") [[ $trigger == exists ]] ;;
    "scheduler jobs create" | "scheduler jobs update" | "scheduler jobs resume" | "scheduler jobs pause") ;;
    *) echo "Unexpected command: $*" >&2; return 1 ;;
  esac
}
# Each case records its calls in a directory of its own.
start() {
  run=$(mktemp -d "$test_dir/case.XXXXXX")
  api_state=$service registry=$digest invoker=$OW_SCHEDULER_SA job_result=ok trigger=missing scaling=works
}
order() {
  sed -nE 's/^(run|scheduler) (jobs (replace|execute|create|update|resume|pause)) .*/\2/p
    s/^run services update open-wearables-([a-z]+) .*--scaling=([a-z0-9]+).*/\1=\2/p' "$run/calls" | paste -sd' '
}
expect() { [[ $(order) == "$1" ]] || fail "unexpected order: $(order)"; }

start
switch_on >/dev/null
expect "jobs replace jobs execute jobs create beat=0 worker=0"
jq -e --arg image "$image" '.spec.template as $e | $e.spec.template.spec as $s | .kind=="Job" and
  $e.metadata.annotations=={"run.googleapis.com/cloudsql-instances":"p:r:db"} and $s.maxRetries==0 and
  $s.serviceAccountName=="ow@example" and $s.volumes==[{name:"sql"}] and ($s.containers|length)==1 and
  ($s.containers[0] | .image==$image and .command==["scripts/start/cloud-run-daily.sh"] and (.env|length)==2 and
    .resources.limits.memory=="1Gi" and has("ports")==false)' "$run/manifest" >/dev/null || fail "job manifest"
[[ ! -e $(cat "$run/manifest-path") ]] || fail "manifest left on disk"
start
trigger=exists
switch_on >/dev/null
expect "jobs replace jobs execute jobs update jobs resume beat=0 worker=0"
start
switch_off >/dev/null
expect "worker=auto beat=auto jobs pause"

refuse() (
  start
  eval "$1"
  set +e
  (set -e; switch_on) >/dev/null 2>&1
  [[ $? != 0 ]] || fail "accepted: $1"
  [[ $1 == scaling=* ]] || ! grep -q -- '--scaling' "$run/calls" || fail "scaled down after: $1"
)
refuse 'api_state=$(jq -c "del(.spec.template.spec.containers[0].env[0])" <<<"$service")'
refuse 'registry=sha256:other'
refuse 'invoker=someone-else'
refuse 'job_result=failed'
refuse 'scaling=ignored'
refuse 'service=$(jq -c ".spec.template.spec.containers[0].envFrom=[1]" <<<"$service")'
refuse 'service=$(jq -c ".spec.template.spec.containers[0].image=\"other\"" <<<"$service")'
echo "On-demand switch, restore and refusal checks passed."
