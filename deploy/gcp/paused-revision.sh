# Called after a successful Cloud Run update while instance count is zero.
# The service's latestReady can still be the old traffic target. Verify the
# specific candidate returned by the update before changing the paused route.
verify_paused_candidate() {
  local service=$1 candidate=$2 image=$3 created=$4 previous=$5
  printf '%s\n%s\n' "$service" "$candidate" |
    jq -es --arg image "$image" --arg created "$created" --arg previous "$previous" '
      . as [$s,$r] |
      $s.metadata.annotations["run.googleapis.com/scalingMode"]=="manual" and
      $s.metadata.annotations["run.googleapis.com/manualInstanceCount"]=="0" and
      $s.metadata.generation!=null and $s.metadata.generation==$s.status.observedGeneration and
      all(["Ready","ConfigurationsReady","RoutesReady"][]; . as $type |
        [$s.status.conditions[]|select(.type==$type)|.status]==["True"]) and
      ($s.status.traffic|length)==1 and $s.status.traffic[0].percent==100 and
      $s.status.traffic[0].tag==null and $s.status.traffic[0].revisionName==$previous and
      $s.status.latestReadyRevisionName==$previous and $created!=$previous and
      $s.status.latestCreatedRevisionName==$created and $r.metadata.name==$created and
      $r.metadata.labels["serving.knative.dev/service"]==$s.metadata.name and
      $s.metadata.uid!=null and $s.metadata.uid==$r.metadata.labels["serving.knative.dev/serviceUid"] and
      ($s.spec.template.metadata.labels["client.knative.dev/nonce"]|length)>0 and
      $s.spec.template.metadata.labels["client.knative.dev/nonce"]==$r.metadata.labels["client.knative.dev/nonce"] and
      ($image|test("@sha256:[0-9a-f]{64}$")) and $r.status.imageDigest==$image and
      $s.spec.template.spec.containers[0].image==$image and
      ($s.spec.template.spec|del(.containers[0].name))==($r.spec|del(.containers[0].name)) and
      ([$r.status.conditions[]|select(.type=="ContainerReady")|.status]==["True"]) and
      ([$r.status.conditions[]|select(.type=="Ready")|[.status,.reason]]==[["True","Retired"]]) and
      ([$r.status.conditions[]|select(.type=="Active")|[.status,.reason]]==[["False","Retired"]])
    ' >/dev/null || fail "paused candidate not verified"
}
route_paused_candidate() {
  local name=$1 image=$2 created=$3 previous=$4 state candidate
  [[ $created == "$name"-* && $previous == "$name"-* ]] || fail "incorrect revision name"
  state=$(describe "$name")
  candidate=$(gcloud run revisions describe "$created" "${flags[@]}" --format=json)
  verify_paused_candidate "$state" "$candidate" "$image" "$created" "$previous"
  gcloud run services update-traffic "$name" "${flags[@]}" --to-revisions="$created=100" --format=none
  describe "$name" | jq -e --arg rev "$created" '
    .metadata.annotations["run.googleapis.com/manualInstanceCount"]=="0" and
    .status.latestCreatedRevisionName==$rev and (.status.traffic|length)==1 and
    .status.traffic[0].revisionName==$rev and .status.traffic[0].percent==100 and .status.traffic[0].tag==null
  ' >/dev/null || fail "paused route mismatch"
  echo "$name pinned to $created; still paused"
}

update_paused_image() {
  local name=$1 image=$2 before previous created
  shift 2
  before=$(describe "$name")
  previous=$(revision <<<"$before")
  jq -e --arg rev "$previous" '
    .metadata.annotations["run.googleapis.com/scalingMode"]=="manual" and
    .metadata.annotations["run.googleapis.com/manualInstanceCount"]=="0" and
    (.status.traffic|length)==1 and .status.traffic[0].revisionName==$rev and
    .status.traffic[0].percent==100 and .status.traffic[0].tag==null
  ' <<<"$before" >/dev/null || fail "service no longer paused: $name"
  created=$(gcloud run services update "$name" "${flags[@]}" --image="$image" "$@" \
    --format='value(status.latestCreatedRevisionName)')
  [[ $created != "$(jq -er '.status.latestCreatedRevisionName' <<<"$before")" ]] ||
    fail "no new paused revision: $name"
  route_paused_candidate "$name" "$image" "$created" "$previous"
}
