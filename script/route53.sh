# shellcheck shell=bash
# Route 53 traffic management functions

function _route53_change_weight() {
  local record_name=$1 record_value=$2 record_type=$3 record_ttl=$4 new_weight=$5
  local change_batch
  change_batch=$(cat <<ENDJSON
{
  "Changes": [{
    "Action": "UPSERT",
    "ResourceRecordSet": {
      "Name": "${record_name}",
      "Type": "${record_type}",
      "SetIdentifier": "${ARCUS_ROUTE53_SET_ID}",
      "Weight": ${new_weight},
      "TTL": ${record_ttl},
      "ResourceRecords": [{"Value": "${record_value}"}]
    }
  }]
}
ENDJSON
)
  aws route53 change-resource-record-sets \
    --hosted-zone-id "$ARCUS_ROUTE53_ZONE_ID" \
    --change-batch "$change_batch"
}

# Returns 0 when drained (or already at weight 0), 2 when it refuses because no
# other datacenter is taking traffic, and 1 on any other error. reboot_node
# calls it in a conditional, where errexit is off, so every failure has to
# return explicitly.
function route53_drain() {
  load

  if [[ "${ARCUS_CERT_SOLVER:-}" != "dns" ]]; then
    echo "Error: drain requires cert-solver=dns (Route 53 must be configured)."
    echo "Run './arcuscmd.sh configure' and select the dns cert solver."
    return 1
  fi

  if [[ -z "${ARCUS_ROUTE53_SET_ID:-}" ]]; then
    echo "Error: .config/route53-set-identifier is not set."
    echo "Run './arcuscmd.sh configure' or write the set identifier to .config/route53-set-identifier."
    return 1
  fi

  if ! command -v aws &>/dev/null; then
    echo "Error: aws CLI not found. Install it to use drain/resume."
    return 1
  fi

  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
  AWS_ACCESS_KEY_ID=$(cat secret/route53-access-key-id) || return 1
  AWS_SECRET_ACCESS_KEY=$(cat secret/route53-secret-access-key) || return 1
  export AWS_DEFAULT_REGION="$ARCUS_ROUTE53_REGION"

  # One listing of the zone's weighted records gives this datacenter's record
  # and the other datacenters' records in its group (same name and type).
  local records parsed
  records=$(aws route53 list-resource-record-sets \
    --hosted-zone-id "$ARCUS_ROUTE53_ZONE_ID" \
    --query "ResourceRecordSets[?Weight!=null]" \
    --output json) || return 1
  parsed=$(printf '%s' "$records" | python3 -c '
import sys, json
own = sys.argv[1]
try:
    records = json.load(sys.stdin)
    mine = [r for r in records if r["SetIdentifier"] == own]
    if not mine:
        sys.exit("Error: no weighted Route 53 record found with set identifier %r" % own)
    r = mine[0]
    peers = [p for p in records
             if p["Name"] == r["Name"] and p["Type"] == r["Type"] and p["SetIdentifier"] != own]
    serving = sum(1 for p in peers if p["Weight"] > 0)
    print("\t".join(str(v) for v in (r["Name"], r["Type"], r["TTL"],
                                     r["ResourceRecords"][0]["Value"], r["Weight"], serving)))
    for p in peers:
        print("  %s: weight %s" % (p["SetIdentifier"], p["Weight"]))
except (ValueError, KeyError, IndexError, TypeError) as e:
    sys.exit("Error: unexpected response from Route 53 (%s: %s)" % (type(e).__name__, e))
' "$ARCUS_ROUTE53_SET_ID") || return 1

  local record_name record_type record_ttl record_value current_weight serving peer_list
  IFS=$'\t' read -r record_name record_type record_ttl record_value current_weight serving \
    <<<"${parsed%%$'\n'*}"
  peer_list=$(tail -n +2 <<<"$parsed")

  if [[ "$current_weight" -eq 0 ]]; then
    echo "Record ${record_name} (set: ${ARCUS_ROUTE53_SET_ID}) is already at weight 0."
    return 0
  fi

  # Only drain while another datacenter is taking traffic. When every record in
  # a weighted group is at weight 0, Route 53 answers with all of them equally,
  # so draining the last one would send traffic back to the drained datacenters
  # instead of away from this one.
  if [[ "$serving" -eq 0 ]]; then
    echo "Refusing to drain ${record_name} (set: ${ARCUS_ROUTE53_SET_ID}): no other datacenter is taking traffic."
    if [[ -n "$peer_list" ]]; then
      echo "Other weighted records for ${record_name} (${record_type}):"
      echo "$peer_list"
      echo "With every record at weight 0 Route 53 answers with all of them, so draining this one"
      echo "would send traffic to the drained datacenters. Run './arcuscmd.sh resume' on one of them first."
    else
      echo "There are no other weighted records for ${record_name} (${record_type}), so Route 53"
      echo "would keep answering with this one at weight 0."
    fi
    return 2
  fi
  echo "Other datacenters for ${record_name}:"
  echo "$peer_list"

  mkdir -p .cache || return 1
  echo "$current_weight" > .cache/route53-saved-weight || return 1
  date +%s > .cache/route53-drain-time || return 1

  if ! _route53_change_weight "$record_name" "$record_value" "$record_type" "$record_ttl" 0; then
    rm -f .cache/route53-saved-weight .cache/route53-drain-time
    echo "Error: changing the Route 53 weight failed."
    return 1
  fi
  echo "Drained: ${record_name} (set: ${ARCUS_ROUTE53_SET_ID}) weight ${current_weight} -> 0"
  echo "Saved previous weight to .cache/route53-saved-weight"
  echo "Run './arcuscmd.sh resume' to restore traffic."
}

function route53_resume() {
  load

  if [[ "${ARCUS_CERT_SOLVER:-}" != "dns" ]]; then
    echo "Error: resume requires cert-solver=dns (Route 53 must be configured)."
    echo "Run './arcuscmd.sh configure' and select the dns cert solver."
    return 1
  fi

  if [[ -z "${ARCUS_ROUTE53_SET_ID:-}" ]]; then
    echo "Error: .config/route53-set-identifier is not set."
    echo "Run './arcuscmd.sh configure' or write the set identifier to .config/route53-set-identifier."
    return 1
  fi

  if [[ ! -f .cache/route53-saved-weight ]]; then
    echo "Error: no saved weight found (.cache/route53-saved-weight)."
    echo "Was this cluster previously drained with './arcuscmd.sh drain'?"
    return 1
  fi

  if ! command -v aws &>/dev/null; then
    echo "Error: aws CLI not found. Install it to use drain/resume."
    return 1
  fi

  local saved_weight
  saved_weight=$(cat .cache/route53-saved-weight)

  export AWS_ACCESS_KEY_ID
  AWS_ACCESS_KEY_ID=$(cat secret/route53-access-key-id)
  export AWS_SECRET_ACCESS_KEY
  AWS_SECRET_ACCESS_KEY=$(cat secret/route53-secret-access-key)
  export AWS_DEFAULT_REGION="$ARCUS_ROUTE53_REGION"

  local record
  record=$(aws route53 list-resource-record-sets \
    --hosted-zone-id "$ARCUS_ROUTE53_ZONE_ID" \
    --query "ResourceRecordSets[?SetIdentifier=='${ARCUS_ROUTE53_SET_ID}']" \
    --output json)

  local count
  count=$(echo "$record" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))")
  if [[ "$count" -eq 0 ]]; then
    echo "Error: no Route 53 record found with set identifier '${ARCUS_ROUTE53_SET_ID}'"
    return 1
  fi

  local record_name record_value record_type record_ttl
  record_name=$(echo "$record" | python3 -c "import sys,json; print(json.load(sys.stdin)[0]['Name'])")
  record_type=$(echo "$record" | python3 -c "import sys,json; print(json.load(sys.stdin)[0]['Type'])")
  record_ttl=$(echo "$record" | python3 -c "import sys,json; print(json.load(sys.stdin)[0]['TTL'])")
  record_value=$(echo "$record" | python3 -c "import sys,json; print(json.load(sys.stdin)[0]['ResourceRecords'][0]['Value'])")

  _route53_change_weight "$record_name" "$record_value" "$record_type" "$record_ttl" "$saved_weight"
  rm -f .cache/route53-saved-weight .cache/route53-drain-time
  echo "Resumed: ${record_name} (set: ${ARCUS_ROUTE53_SET_ID}) weight 0 -> ${saved_weight}"
}

function _format_drain_duration() {
  local elapsed=$1
  local hours=$(( elapsed / 3600 ))
  local minutes=$(( (elapsed % 3600) / 60 ))
  if [[ $hours -gt 0 ]]; then
    echo "${hours}h ${minutes}m"
  else
    echo "${minutes}m"
  fi
}

function auto_resume() {
  [[ -f .cache/route53-drain-time ]] || return 0

  local drain_time now elapsed threshold=14400
  drain_time=$(cat .cache/route53-drain-time)
  now=$(date +%s)
  elapsed=$(( now - drain_time ))
  [[ $elapsed -ge $threshold ]] || return 0

  local duration
  duration=$(_format_drain_duration "$elapsed")
  echo "Auto-resuming: cluster has been drained for ${duration}."
  route53_resume
  _notify_discord "Auto-resumed traffic after ${duration} drained" "$_NOTIFY_COLOR_ORANGE"
}

function _check_drain_timeout() {
  [[ -f .cache/route53-drain-time ]] || return 0
  [[ -t 0 ]] || return 0  # skip if not interactive

  local drain_time now elapsed threshold=14400
  drain_time=$(cat .cache/route53-drain-time)
  now=$(date +%s)
  elapsed=$(( now - drain_time ))
  [[ $elapsed -ge $threshold ]] || return 0

  local duration
  duration=$(_format_drain_duration "$elapsed")
  echo ""
  echo "WARNING: Cluster has been drained for ${duration}."
  local answer=''
  prompt answer "Resume traffic now? [y/N]:"
  if [[ "$answer" =~ ^[Yy]$ ]]; then
    route53_resume
  fi
  echo ""
}
