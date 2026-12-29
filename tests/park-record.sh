#!/usr/bin/env bash
# Tests for the record that park writes. aws and kubectl are stubs; jq is real.
# Run: tests/park-record.sh
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script="$here/../eks-park"
work=$(mktemp -d "${TMPDIR:-/var/tmp}/eks-park-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"

# aws: SSM reads come from $STUB_RECORD, describe-nodegroup from $STUB_SCALING.
cat > "$work/bin/aws" <<'STUB'
#!/usr/bin/env bash
args="$*"
case "$args" in
  *"ssm get-parameter"*)
    [ -s "$STUB_RECORD" ] || { echo "An error occurred (ParameterNotFound) when calling the GetParameter operation: " >&2; exit 254; }
    cat "$STUB_RECORD" ;;
  *"eks list-nodegroups"*) echo "workers" ;;
  *"eks describe-nodegroup"*"scalingConfig"*) cat "$STUB_SCALING" ;;
  *"eks describe-nodegroup"*"autoScalingGroups"*) echo "asg-workers" ;;
  *"autoscaling describe-auto-scaling-groups"*) : ;;
  *) echo "stub: unexpected call: aws $args" >&2; exit 99 ;;
esac
STUB
cat > "$work/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"get nodes"*|*"get cronjobs"*|*"get deploy"*) echo '{"items":[]}' ;;
  *"get --raw /readyz"*) : ;;
  *) echo "stub: unexpected call: kubectl $*" >&2; exit 99 ;;
esac
STUB
chmod +x "$work/bin/aws" "$work/bin/kubectl"

fail=0; pass=0
check() {   # $1 = name, $2 = expected, $3 = actual
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok   $1"
  else fail=$((fail + 1)); echo "FAIL $1: expected $2, got $3"; fi
}

# Runs park --dry-run and prints one field of the record it would write.
recorded() {   # $1 = field of .nodegroups.workers
  STUB_RECORD="$work/record.json" STUB_SCALING="$work/scaling.json" \
  PATH="$work/bin:$PATH" AWS_REGION=us-east-1 \
    "$script" park demo --skip-image-check --dry-run 2>&1 \
    | sed -n 's/.*DRY: write [^ ]*: //p' | head -1 | jq -r ".nodegroups.workers.$1"
}

# 1. Parked, then the autoscaler raised the group to 1 with minimum 0. Park again.
echo '{"parked":true,"parkedAt":"2026-12-01T00:00:00Z","nodegroups":{"workers":{"minSize":2,"maxSize":5,"desiredSize":3}}}' > "$work/record.json"
echo '{"minSize":0,"maxSize":5,"desiredSize":1}' > "$work/scaling.json"
check "raised group keeps recorded minSize"     2 "$(recorded minSize)"
check "raised group keeps recorded desiredSize" 3 "$(recorded desiredSize)"
check "raised group keeps recorded maxSize"     5 "$(recorded maxSize)"

# 2. A record of an undone park describes nothing current: the live sizes are recorded.
echo '{"parked":false,"nodegroups":{"workers":{"minSize":2,"maxSize":5,"desiredSize":3}}}' > "$work/record.json"
echo '{"minSize":1,"maxSize":4,"desiredSize":2}' > "$work/scaling.json"
check "undone record: live minSize recorded"     1 "$(recorded minSize)"
check "undone record: live desiredSize recorded" 2 "$(recorded desiredSize)"

# 3. No record: the live sizes are recorded.
: > "$work/record.json"
check "no record: live maxSize recorded" 4 "$(recorded maxSize)"

# 4. Parked, group still at 0: record unchanged.
echo '{"parked":true,"parkedAt":"2026-12-01T00:00:00Z","nodegroups":{"workers":{"minSize":2,"maxSize":5,"desiredSize":3}}}' > "$work/record.json"
echo '{"minSize":0,"maxSize":5,"desiredSize":0}' > "$work/scaling.json"
check "group at 0 keeps recorded minSize" 2 "$(recorded minSize)"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
