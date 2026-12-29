#!/usr/bin/env bash
# Tests for reads that fail. A failed read must never count as an empty answer.
# aws and kubectl are stubs over files in a temporary folder; jq is real. A call
# the stubs do not know fails, and the test at the end reports it.
# Run: tests/failed-reads.sh
# EKS_PARK=path runs the same tests against another copy of the script.
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script="${EKS_PARK:-$here/../eks-park}"
work=$(mktemp -d "${TMPDIR:-/var/tmp}/eks-park-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"

export WORLD="$work/world"            # what the stubs answer from
export UNEXPECTED="$work/unexpected"  # calls the stubs do not know
: > "$UNEXPECTED"

# Nothing here can reach a real account or cluster, even past the stubs.
export AWS_REGION=us-east-1 AWS_ACCESS_KEY_ID=stub AWS_SECRET_ACCESS_KEY=stub
export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null
export AWS_EC2_METADATA_DISABLED=true KUBECONFIG=/dev/null
unset AWS_PROFILE AWS_SESSION_TOKEN

# ---------------------------------------------------------------------------
# Stubs. $WORLD/fail holds "pattern<TAB>message" lines: a call whose arguments
# match the pattern fails with that message.
# ---------------------------------------------------------------------------

cat > "$work/bin/fail-if-told" <<'STUB'
#!/usr/bin/env bash
# $1 = the call. Exits 1 after printing the message when the call has to fail.
while IFS=$'\t' read -r pattern message; do
  [ -n "$pattern" ] || continue
  if [[ "$1" == *$pattern* ]]; then echo "$message" >&2; exit 1; fi
done < "$WORLD/fail"
exit 0
STUB

cat > "$work/bin/aws" <<'STUB'
#!/usr/bin/env bash
args="$*"
echo "aws $args" >> "$WORLD/calls"
"$(dirname "$0")/fail-if-told" "$args" || exit 254
value_of() {   # $1 = option, rest = the arguments
  local want=$1 prev="" word; shift
  for word in "$@"; do [ "$prev" = "$want" ] && { printf '%s' "$word"; return; }; prev=$word; done
}
nodegroup=$(value_of --nodegroup-name "$@")
zone=$(value_of --hosted-zone-id "$@")
case "$args" in
  *"ssm get-parameter "*)
    if [ -e "$WORLD/record-reads-left" ]; then
      left=$(cat "$WORLD/record-reads-left")
      [ "$left" -gt 0 ] || { echo "An error occurred (ThrottlingException) when calling the GetParameter operation: Rate exceeded" >&2; exit 254; }
      echo $((left - 1)) > "$WORLD/record-reads-left"
    fi
    if [ -e "$WORLD/noise" ]; then echo "a deprecation notice" >&2; fi
    if [ -e "$WORLD/record" ]; then cat "$WORLD/record"
    else echo "An error occurred (ParameterNotFound) when calling the GetParameter operation: " >&2; exit 254; fi ;;
  *"ssm put-parameter "*) value_of --value "$@" > "$WORLD/record" ;;
  *"eks list-nodegroups"*) printf 'workers\tbatch\n' ;;
  *"eks describe-nodegroup"*scalingConfig*) cat "$WORLD/size.$nodegroup" ;;
  *"eks describe-nodegroup"*autoScalingGroups*) echo "asg-$nodegroup" ;;
  *"eks update-nodegroup-config"*)
    [ "$(cat "$WORLD/autoscaler-polls")" = 0 ] || echo "$nodegroup" >> "$WORLD/scaled-too-early"
    value_of --scaling-config "$@" \
      | sed -E 's/minSize=([0-9]+),maxSize=([0-9]+),desiredSize=([0-9]+)/{"minSize":\1,"maxSize":\2,"desiredSize":\3}/' \
      > "$WORLD/size.$nodegroup" ;;
  *"autoscaling describe-auto-scaling-groups"*"length("*) echo 1 ;;
  *"autoscaling describe-auto-scaling-groups"*)
    for group in workers batch; do
      if [[ "$args" == *"asg-$group"* ]] && [ -e "$WORLD/instance.$group" ]; then echo "i-$group"; fi
    done ;;
  *"autoscaling delete-tags"*|*"autoscaling create-or-update-tags"*) : ;;
  *"ec2 terminate-instances"*)
    for group in workers batch; do
      if [[ "$args" == *"i-$group"* ]]; then rm -f "$WORLD/instance.$group"; fi
    done ;;
  *"resourcegroupstaggingapi get-resources"*"--resource-arn-list"*) cat "$WORLD/owned" ;;
  *"resourcegroupstaggingapi get-resources"*"Key=elbv2.k8s.aws/cluster"*)
    [ ! -e "$WORLD/lb-deleted" ] && echo "arn:aws:elasticloadbalancing:us-east-1:111111111111:loadbalancer/app/demo-lb/abc" ;;
  *"resourcegroupstaggingapi get-resources"*) : ;;
  *"elbv2 describe-load-balancers"*"--load-balancer-arns"*)
    printf 'demo-lb\tdemo-lb.elb.example\tZLB\n' ;;
  *"elbv2 describe-load-balancers"*"--names demo-lb"*) printf 'demo-lb-2.elb.example\tZLB\n' ;;
  *"elbv2 describe-target-groups"*) printf 'tg-one\ttg-two\n' ;;
  *"elbv2 describe-target-health"*) cat "$WORLD/healthy" ;;
  *"elbv2 delete-load-balancer"*) : > "$WORLD/lb-deleted" ;;
  *"route53 list-hosted-zones"*) cat "$WORLD/zones" ;;
  *"route53 list-resource-record-sets"*"--start-record-name"*)
    NAME=$(value_of --start-record-name "$@") jq -c \
      '{ResourceRecordSets: [.ResourceRecordSets[] | select(.Name == env.NAME)]}' "$WORLD/records.$zone" ;;
  *"route53 list-resource-record-sets"*) cat "$WORLD/records.$zone" ;;
  *"route53 change-resource-record-sets"*)
    changed=$(jq -c --argjson new "$(value_of --change-batch "$@")" \
      '$new.Changes[0].ResourceRecordSet as $set
       | .ResourceRecordSets = [.ResourceRecordSets[] | select(.Name != $set.Name)] + [$set]' "$WORLD/records.$zone")
    echo "$changed" > "$WORLD/records.$zone"
    echo /change/C1 ;;
  *"route53 get-change"*) echo INSYNC ;;
  *"cloudfront list-distributions"*) cat "$WORLD/distributions" ;;
  *) echo "aws $args" >> "$UNEXPECTED"; echo "stub: unexpected call: aws $args" >&2; exit 99 ;;
esac
STUB

cat > "$work/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
args="$*"
echo "kubectl $args" >> "$WORLD/calls"
"$(dirname "$0")/fail-if-told" "$args" || exit 1
case "$args" in
  *"get --raw /readyz"*) echo ok ;;
  *"get deploy -A"*)
    jq -nc --argjson n "$(cat "$WORLD/autoscaler-replicas")" '{items: [{
      metadata: {namespace: "kube-system", name: "cluster-autoscaler", labels: {}},
      spec: {replicas: $n, selector: {matchLabels: {app: "cluster-autoscaler"}}}}]}' ;;
  *"scale deploy cluster-autoscaler --replicas="*) echo "${args##*--replicas=}" > "$WORLD/autoscaler-replicas" ;;
  *"-n kube-system get pods -l app=cluster-autoscaler -o json"*)
    # An evicted pod stays listed as Failed. It runs nothing.
    left=$(cat "$WORLD/autoscaler-polls")
    evicted='{"metadata":{"name":"ca-evicted"},"status":{"phase":"Failed"}}'
    if [ "$left" = 0 ]; then echo "{\"items\":[$evicted]}"
    else
      [ "$left" = forever ] || echo $((left - 1)) > "$WORLD/autoscaler-polls"
      echo "{\"items\":[$evicted,{\"metadata\":{\"name\":\"ca\",\"deletionTimestamp\":\"2026-12-01T00:00:00Z\"},\"status\":{\"phase\":\"Running\"}}]}"
    fi ;;
  *"get pods -A -o json"*)
    left=$(cat "$WORLD/pod-reads-that-fail" 2>/dev/null || echo 0)
    if [ "$left" != 0 ]; then
      echo $((left - 1)) > "$WORLD/pod-reads-that-fail"
      echo "Unable to connect to the server" >&2; exit 1
    fi
    cat "$WORLD/pods" 2>/dev/null || echo '{"items":[]}' ;;
  *"get nodes -o json"*)
    for group in workers batch; do
      jq -c --arg g "$group" 'range(.desiredSize) as $i | {
        metadata: {name: "node-\($g)-\($i)", labels: {"eks.amazonaws.com/nodegroup": $g}}, spec: {},
        status: {conditions: [{type: "Ready", status: "True"}]}}' "$WORLD/size.$group"
    done | jq -sc '{items: .}' ;;
  *"get cronjobs -A"*)
    echo '{"items":[{"metadata":{"namespace":"jobs","name":"nightly"},"spec":{"suspend":false,"jobTemplate":{"spec":{"template":{"spec":{}}}}}}]}' ;;
  *"get cronjob nightly"*) echo cronjob.batch/nightly ;;
  *"patch cronjob nightly"*) : ;;
  *) echo "kubectl $args" >> "$UNEXPECTED"; echo "stub: unexpected call: kubectl $args" >&2; exit 99 ;;
esac
STUB

# The waits poll. No test needs the real pause between two polls.
printf '#!/usr/bin/env bash\nexit 0\n' > "$work/bin/sleep"
chmod +x "$work/bin/"*

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

parked_record='{"parked":true,"parkedAt":"2026-12-01T00:00:00Z","nodegroups":{"workers":{"minSize":2,"maxSize":5,"desiredSize":3},"batch":{"minSize":0,"maxSize":4,"desiredSize":1}},"cronjobs":["jobs/nightly"],"loadBalancers":[],"autoscaler":{"namespace":"kube-system","name":"cluster-autoscaler","replicas":2}}'

# A running cluster: two nodegroups, an autoscaler, one load balancer that lost
# its targets, and one DNS record aimed at it in the first of two zones.
running() {
  rm -rf "$WORLD"; mkdir "$WORLD"
  : > "$WORLD/calls"; : > "$WORLD/fail"
  echo '{"minSize":2,"maxSize":5,"desiredSize":3}' > "$WORLD/size.workers"
  echo '{"minSize":0,"maxSize":4,"desiredSize":1}' > "$WORLD/size.batch"
  : > "$WORLD/instance.workers"; : > "$WORLD/instance.batch"
  echo 2 > "$WORLD/autoscaler-replicas"; echo 0 > "$WORLD/autoscaler-polls"
  echo 1 > "$WORLD/owned"; echo 0 > "$WORLD/healthy"
  echo '{"HostedZones":[{"Id":"/hostedzone/ZONE1","Name":"one.example."},{"Id":"/hostedzone/ZONE2","Name":"two.example."}]}' > "$WORLD/zones"
  echo '{"ResourceRecordSets":[{"Name":"www.one.example.","Type":"A","AliasTarget":{"HostedZoneId":"ZLB","DNSName":"dualstack.demo-lb.elb.example.","EvaluateTargetHealth":true}}]}' > "$WORLD/records.ZONE1"
  echo '{"ResourceRecordSets":[]}' > "$WORLD/records.ZONE2"
  echo '{"DistributionList":{"Items":[{"Comment":"Parked page for one.example","DomainName":"page.cloudfront.example"}]}}' > "$WORLD/distributions"
}

# The same cluster, parked.
parked() {
  running
  echo "$parked_record" > "$WORLD/record"
  echo '{"minSize":0,"maxSize":5,"desiredSize":0}' > "$WORLD/size.workers"
  echo '{"minSize":0,"maxSize":4,"desiredSize":0}' > "$WORLD/size.batch"
  rm -f "$WORLD/instance.workers" "$WORLD/instance.batch"
  echo 0 > "$WORLD/autoscaler-replicas"
}

no_dns() { echo '{"HostedZones":[]}' > "$WORLD/zones"; }

aws_error() {   # $1 = error code
  echo "An error occurred ($1) when calling the operation: stub"
}
break_call() { printf '%s\t%s\n' "$1" "$2" >> "$WORLD/fail"; }   # $1 = pattern, $2 = message
repair_calls() { : > "$WORLD/fail"; }

code=0; output=""
run_it() {   # arguments of eks-park
  output=$(PATH="$work/bin:$PATH" "$script" "$1" demo --timeout 5 "${@:2}" 2>&1); code=$?
}
park_it() { run_it park --skip-image-check --timeout 1 "$@"; }

fail=0; pass=0
check() {   # $1 = name, $2 = expected, $3 = actual
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok   $1"
  else fail=$((fail + 1)); echo "FAIL $1: expected $2, got $3"; fi
}
says() {   # $1 = name, $2 = text the output must have
  if [[ "$output" == *"$2"* ]]; then check "$1" yes yes; else check "$1" "output with \"$2\"" "$(tail -2 <<<"$output")"; fi
}
calls() { grep -c -E -e "$1" "$WORLD/calls"; }
changes='put-parameter|update-nodegroup-config|terminate-instances|delete-tags|create-or-update-tags|delete-load-balancer|change-resource-record-sets|kubectl.* (scale|patch) '
in_record() { jq -c "$1" "$WORLD/record" 2>/dev/null; }
page_of_www() { jq -r '.ResourceRecordSets[] | select(.Name | startswith("www")) | .AliasTarget.DNSName' "$WORLD/records.ZONE1"; }

# ---------------------------------------------------------------------------
echo "# The record"
# ---------------------------------------------------------------------------

for action in park unpark status; do
  for reason in ThrottlingException AccessDeniedException; do
    parked; break_call "ssm get-parameter" "$(aws_error $reason)"
    if [ "$action" = park ]; then park_it; else run_it "$action"; fi
    check "$action, $reason: exits 1" 1 "$code"
    says  "$action, $reason: prints the AWS error" "$reason"
    says  "$action, $reason: says what it could not read" "cannot read the record"
    check "$action, $reason: changes nothing" 0 "$(calls "$changes")"
    check "$action, $reason: record as it was" "$parked_record" "$(cat "$WORLD/record")"
  done
  for bad in 'not json' '' '[]' '{"parked":true}' '{"parked":true,"nodegroups":{"workers":{"minSize":null}}}'; do
    parked; printf '%s\n' "$bad" > "$WORLD/record"
    if [ "$action" = park ]; then park_it; else run_it "$action"; fi
    check "$action, record '$bad': exits 1" 1 "$code"
    says  "$action, record '$bad': says so" "is not a record"
    check "$action, record '$bad': changes nothing" 0 "$(calls "$changes")"
  done
done

running; park_it
check "no record yet: park works" 0 "$code"
check "no record yet: sizes recorded" 3 "$(in_record .nodegroups.workers.desiredSize)"

parked; : > "$WORLD/noise"; run_it unpark --no-check
check "a notice on stderr does not spoil the record" 0 "$code"
check "unpark restores the size" 3 "$(jq .desiredSize "$WORLD/size.workers")"
check "unpark starts the autoscaler" 2 "$(cat "$WORLD/autoscaler-replicas")"
check "unpark closes the record" false "$(in_record .parked)"
check "unpark keeps the sizes in the record" 3 "$(in_record .nodegroups.workers.desiredSize)"

# The record can be read at the start and not later. DNS that moved must be in it.
running; echo 1 > "$WORLD/record-reads-left"; park_it --delete-lbs
check "later read fails: moved DNS is in the record" '["www.one.example."]' "$(in_record '[.loadBalancers[].records[].name]')"
check "later read fails: sizes still in the record" 3 "$(in_record .nodegroups.workers.desiredSize)"

running; break_call "ssm put-parameter" "$(aws_error AccessDeniedException)"; park_it
check "record not written: exits 1" 1 "$((code != 0))"
check "record not written: nothing else changes" 0 "$(calls "${changes#put-parameter|}")"

# ---------------------------------------------------------------------------
echo "# Load balancers and DNS"
# ---------------------------------------------------------------------------

running; park_it --delete-lbs
check "DNS found: exits 0" 0 "$code"
check "DNS found: record on the parked page" page.cloudfront.example "$(page_of_www)"
check "DNS found: load balancer deleted" 1 "$(calls delete-load-balancer)"
check "DNS found: record saved before DNS changes" put-parameter \
  "$(grep -o -E 'put-parameter|change-resource-record-sets' "$WORLD/calls" | sed -n 2p)"
run_it unpark --no-check
check "unpark: exits 0" 0 "$code"
check "unpark: record on the rebuilt load balancer" demo-lb-2.elb.example "$(page_of_www)"

running; no_dns; park_it --delete-lbs --parked-page page.example
check "no DNS found: exits 0" 0 "$code"
check "no DNS found: load balancer kept" 0 "$(calls delete-load-balancer)"
says  "no DNS found: says why" "no DNS record found"
says  "no DNS found: names the option" "--allow-dangling"

running; no_dns; park_it --delete-lbs --allow-dangling
check "no DNS found, --allow-dangling: deleted" 1 "$(calls delete-load-balancer)"
says  "no DNS found, --allow-dangling: says so" "no DNS record found"

running; park_it --delete-lbs --zone one.example --zone missing.example
check "a named zone is missing: load balancer kept" 0 "$(calls delete-load-balancer)"
says  "a named zone is missing: says so" "no hosted zone named missing.example"

for option in "" --allow-dangling; do
  for call in "list-hosted-zones" "list-resource-record-sets --hosted-zone-id ZONE1" "list-resource-record-sets --hosted-zone-id ZONE2"; do
    running; break_call "$call" "$(aws_error Throttling)"
    park_it --delete-lbs --parked-page page.example ${option:+"$option"}
    check "$call fails $option: load balancer kept" 0 "$(calls delete-load-balancer)"
    check "$call fails $option: no DNS change" 0 "$(calls change-resource-record-sets)"
    check "$call fails $option: exits 1" 1 "$code"
    says  "$call fails $option: prints the AWS error" "(Throttling)"
    says  "$call fails $option: says why" "cannot"
    check "$call fails $option: nodes are parked and recorded" "0 3" \
      "$(jq .desiredSize "$WORLD/size.workers") $(in_record .nodegroups.workers.desiredSize)"
  done
done

running; break_call "cloudfront" "$(aws_error AccessDenied)"; park_it --delete-lbs --allow-dangling
check "CloudFront fails: load balancer kept" 0 "$(calls delete-load-balancer)"
check "CloudFront fails: exits 1" 1 "$code"
says  "CloudFront fails: prints the AWS error" "(AccessDenied)"

running; break_call "cloudfront" "$(aws_error AccessDenied)"; park_it --delete-lbs --parked-page page.example
check "CloudFront fails, --parked-page: not needed, deleted" "0 1" "$code $(calls delete-load-balancer)"

running; break_call "cloudfront" "Could not connect to the endpoint URL"
park_it --region us-gov-west-1 --delete-lbs --allow-dangling
check "GovCloud has no CloudFront: --allow-dangling still deletes" "0 1" "$code $(calls delete-load-balancer)"

# The first run moves DNS and cannot delete. The second finds no record aimed at
# the load balancer any more, because the first moved it.
running; break_call "delete-load-balancer" "$(aws_error Throttling)"; park_it --delete-lbs
check "delete fails: exits 1" 1 "$((code != 0))"
repair_calls; park_it --delete-lbs
check "park again: exits 0" 0 "$code"
check "park again: load balancer deleted" yes "$([ -e "$WORLD/lb-deleted" ] && echo yes)"
check "park again: moved DNS still in the record" '["www.one.example."]' "$(in_record '[.loadBalancers[].records[].name]')"

# ---------------------------------------------------------------------------
echo "# Is the load balancer in use"
# ---------------------------------------------------------------------------

for call in "describe-target-groups" "describe-target-health --target-group-arn tg-one" "describe-target-health --target-group-arn tg-two" \
            "--resource-arn-list" "elbv2 describe-load-balancers" "Key=elbv2.k8s.aws/cluster" "Key=kubernetes.io/cluster/"; do
  running; break_call "$call" "$(aws_error Throttling)"; park_it --only batch --delete-lbs
  check "$call fails: load balancer kept" 0 "$(calls delete-load-balancer)"
  check "$call fails: no DNS change" 0 "$(calls change-resource-record-sets)"
  check "$call fails: exits 1" 1 "$code"
  says  "$call fails: says why" "cannot"
  says  "$call fails: prints the AWS error" "(Throttling)"
done

running; echo 1 > "$WORLD/healthy"; park_it --only batch --delete-lbs
check "healthy targets: kept, exits 0" "0 0" "$code $(calls delete-load-balancer)"
running; echo 0 > "$WORLD/owned"; park_it --delete-lbs
check "in-tree Service: kept, exits 0" "0 0" "$code $(calls delete-load-balancer)"
running; break_call "elbv2 describe-load-balancers" "$(aws_error LoadBalancerNotFound)"; park_it --delete-lbs
check "already deleted: skipped, exits 0" "0 0" "$code $(calls delete-load-balancer)"
running; break_call "describe-target-health" "$(aws_error Throttling)"; run_it status
says  "status: unread health is not a number" "unknown"

# ---------------------------------------------------------------------------
echo "# Waiting for the autoscaler"
# ---------------------------------------------------------------------------

running; echo 3 > "$WORLD/autoscaler-polls"; run_it park --skip-image-check --timeout 30
check "pod goes after 3 polls: exits 0" 0 "$code"
check "pod goes after 3 polls: no nodegroup scaled before" none "$(cat "$WORLD/scaled-too-early" 2>/dev/null || echo none)"

for reason in stays unreadable; do
  running; echo forever > "$WORLD/autoscaler-polls"
  [ "$reason" = stays ] || break_call "get pods -l" "Error from server (Forbidden): pods is forbidden"
  park_it
  check "pod $reason: exits 1" 1 "$code"
  check "pod $reason: no nodegroup scaled" 0 "$(calls 'update-nodegroup-config|terminate-instances')"
  says  "pod $reason: says how to go on" "unpark"
  repair_calls; echo 0 > "$WORLD/autoscaler-polls"; run_it unpark --no-check
  check "pod $reason: unpark works" 0 "$code"
  check "pod $reason: unpark starts the autoscaler" 2 "$(cat "$WORLD/autoscaler-replicas")"
  check "pod $reason: unpark leaves the size" 3 "$(jq .desiredSize "$WORLD/size.workers")"
done

# Park, stop at the limit, park again: the replicas to restore are still known.
running; echo forever > "$WORLD/autoscaler-polls"; park_it
echo 0 > "$WORLD/autoscaler-polls"; park_it
check "park again after the limit: exits 0" 0 "$code"
check "park again after the limit: replicas in the record" 2 "$(in_record .autoscaler.replicas)"

running; echo forever > "$WORLD/autoscaler-polls"; park_it --only batch
check "partial park does not stop or wait for the autoscaler" "0 2" "$code $(cat "$WORLD/autoscaler-replicas")"

# ---------------------------------------------------------------------------
echo "# Other reads before the first change"
# ---------------------------------------------------------------------------

for call in "eks list-nodegroups" "scalingConfig" "autoScalingGroups[].name" "get deploy -A" "get nodes" "get cronjobs -A"; do
  for selection in "" batch; do
    running; break_call "$call" "stub: call refused"; park_it ${selection:+--only "$selection"}
    check "$call fails, --only '$selection': exits 1" 1 "$((code != 0))"
    check "$call fails, --only '$selection': changes nothing" 0 "$(calls "$changes")"
    says  "$call fails, --only '$selection': says why" "ERROR: cannot"
  done
done

parked; break_call "get cronjob nightly" "Unable to connect to the server"; run_it unpark --no-check
check "unpark, CronJob unreadable: resumed, not taken for deleted" 1 "$(calls 'patch cronjob nightly')"

# ---------------------------------------------------------------------------
echo "# The pod check"
# ---------------------------------------------------------------------------

running; run_it check --pod-settle 0
check "check, pods listed: exits 0" 0 "$code"
says  "check, pods listed: says so" "pods: none that cannot start"

running; break_call "get pods -A" "Error from server (Forbidden): pods is forbidden"; run_it check --pod-settle 0
check "check, pods unreadable: exits 1" 1 "$code"
says  "check, pods unreadable: prints the error" "pods is forbidden"
says  "check, pods unreadable: says what it could not read" "ERROR: cannot list the pods"
check "check, pods unreadable: does not say all is well" 0 "$(grep -c 'none that cannot start' <<<"$output")"

parked; break_call "get pods -A" "Unable to connect to the server"; run_it unpark --pod-settle 0
check "unpark, pods unreadable: exits 1" 1 "$code"
check "unpark, pods unreadable: the unpark itself is recorded" false "$(in_record .parked)"

running; echo 2 > "$WORLD/pod-reads-that-fail"; run_it check --pod-settle 30
check "check, pods readable at the third try: exits 0" 0 "$code"
check "check, pods readable at the third try: it did retry" 3 "$(calls 'get pods -A')"

running
echo '{"items":[{"metadata":{"namespace":"apps","name":"web"},"status":{"phase":"Pending","containerStatuses":[{"state":{"waiting":{"reason":"InvalidImageName"}}}]}}]}' > "$WORLD/pods"
run_it check --pod-settle 0
check "check, a pod that cannot start: exits 1" 1 "$code"
says  "check, a pod that cannot start: names it" "apps/web"

# ---------------------------------------------------------------------------
echo "# Dry run"
# ---------------------------------------------------------------------------

for healthy in 0 1; do
  running; echo "$healthy" > "$WORLD/healthy"; echo forever > "$WORLD/autoscaler-polls"; park_it --delete-lbs --dry-run
  check "dry park, $healthy healthy: exits 0" 0 "$code"
  check "dry park, $healthy healthy: changes nothing" 0 "$(calls "$changes")"
  says  "dry park, $healthy healthy: says so" "DRY RUN: nothing changed"
done
running; no_dns; echo 1 > "$WORLD/healthy"; park_it --delete-lbs --dry-run
says  "dry park, no DNS: says a park keeps the load balancer" "no DNS record found"
parked; run_it unpark --dry-run
check "dry unpark: exits 0" 0 "$code"
check "dry unpark: changes nothing" 0 "$(calls "$changes")"

# ---------------------------------------------------------------------------
check "no call the stubs do not know" "" "$(sort -u "$UNEXPECTED")"
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
