#!/usr/bin/env bash
# No network or cloud credentials: exercise both traffic modes and refusal paths.
set -euo pipefail
source "$(dirname "$0")/upgrade-common.sh"
test_dir=$(mktemp -d /tmp/ow-mock.XXXXXXXX)
trap 'rm -r "$test_dir"' EXIT
service=open-wearables-api
image="example@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
gcloud() {
  case "$1 $2 $3" in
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
for stage in 1 2; do
  schema=6b11080054a0
  if [[ $stage == 2 ]]; then schema=e9413ac05e3b; fi
  (
    cd "$test_dir"
    echo "$schema|1|1|2" >before
    echo test >open_wearables.dump.gpg
    shasum -a 256 open_wearables.dump.gpg before >SHA256SUMS
    shasum -a 256 SHA256SUMS >rehearsal.ok
  )
  backup_status=SUCCESSFUL
  check_backup
  backup_status=RUNNING
  set +e
  (
    set -e
    check_backup
  ) >/dev/null 2>&1
  rc=$?
  set -e
  [[ $rc -ne 0 ]]
done
echo "Mock traffic and backup gate tests passed."
