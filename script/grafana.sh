# shellcheck shell=bash
# Grafana alert silence management

GRAFANA_URL="http://grafana-service.default.svc.cluster.local:3000"
GRAFANA_SECRET_NAME="grafana-api-token"

# GRAFANA_URL under the path the running Grafana serves from (.config/admin-path,
# as its pod's GF_SERVER_ROOT_URL has it, so a path changed since the last apply
# doesn't matter). Grafana 13 still answers /api/... at the root under a path,
# but that's an exemption in its redirect, not something it documents.
_grafana_url() {
  local root
  root=$(kubectl get pod grafana-0 \
    -o jsonpath='{.spec.containers[?(@.name=="grafana")].env[?(@.name=="GF_SERVER_ROOT_URL")].value}' 2>/dev/null) || root=""
  root=${root#*://}
  if [[ "$root" == */* ]]; then root=${root#*/}; else root=""; fi
  root=${root%/}
  printf '%s%s' "$GRAFANA_URL" "${root:+/${root}}"
}

_grafana_get_token() {
  kubectl get secret "$GRAFANA_SECRET_NAME" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d
}

# The token and the admin password reach curl in a config on stdin (-K -), never
# in an argument, where ps on the host or in the pod would show them. Callers'
# extra arguments (a JSON body) hold no secrets.
_grafana_api() {
  local token
  token=$(_grafana_get_token)
  local method=$1 path=$2
  shift 2
  kubectl exec -i statefulset/grafana -- curl -sf -K - -X "$method" \
    -H "Content-Type: application/json" \
    "$(_grafana_url)${path}" "$@" \
    <<< "header = $(_curl_config_quote "Authorization: Bearer ${token}")"
}

_ensure_grafana_token() {
  if kubectl get secret "$GRAFANA_SECRET_NAME" &>/dev/null; then
    return 0
  fi

  echo "No Grafana API token found. Creating a service account..."
  echo "You will need the Grafana admin password (one-time setup)."
  echo ""

  # Callers run this as '_ensure_grafana_token || return 1', which turns
  # errexit off in here, so every step checks its own failure
  local password auth
  if ! prompt_secret password "Grafana admin password:" || [[ -z "$password" ]]; then
    echo "Error: no Grafana admin password entered."
    return 1
  fi
  auth="user = $(_curl_config_quote "admin:${password}")"
  local url
  url=$(_grafana_url)

  # Create service account
  local sa_response
  sa_response=$(kubectl exec -i statefulset/grafana -- curl -sf -K - -X POST \
    -H "Content-Type: application/json" \
    "${url}/api/serviceaccounts" \
    -d '{"name":"arcuscmd","role":"Editor"}' <<< "$auth") || {
    echo "Error: failed to create service account. Check the admin password."
    return 1
  }

  # From here on Grafana has the service account, and creating it again fails
  local orphaned="Grafana now has an 'arcuscmd' service account, which stops this creating another: delete it under Administration > Users and access > Service accounts, then run this again."

  local sa_id
  sa_id=$(echo "$sa_response" | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])")

  # Create token for the service account (an empty sa_id fails here too)
  local token_response
  token_response=$(kubectl exec -i statefulset/grafana -- curl -sf -K - -X POST \
    -H "Content-Type: application/json" \
    "${url}/api/serviceaccounts/${sa_id}/tokens" \
    -d '{"name":"arcuscmd-token"}' <<< "$auth") || {
    echo "Error: failed to create API token."
    echo "$orphaned"
    return 1
  }

  local token
  token=$(echo "$token_response" | python3 -c "import sys,json; print(json.load(sys.stdin)['key'])") && [[ -n "$token" ]] || {
    echo "Error: Grafana's reply to the token request had no token."
    echo "$orphaned"
    return 1
  }

  if ! printf '%s' "$token" | kubectl create secret generic "$GRAFANA_SECRET_NAME" --from-file=token=/dev/stdin; then
    echo "Error: failed to save the API token to secret/${GRAFANA_SECRET_NAME}."
    echo "$orphaned"
    return 1
  fi
  echo "Grafana API token saved to secret/${GRAFANA_SECRET_NAME}"
}

silence_alerts() {
  _ensure_grafana_token || return 1

  local duration="${1:-2h}"

  # Parse duration into seconds
  local seconds=0
  if [[ "$duration" =~ ^([0-9]+)h$ ]]; then
    seconds=$(( BASH_REMATCH[1] * 3600 ))
  elif [[ "$duration" =~ ^([0-9]+)m$ ]]; then
    seconds=$(( BASH_REMATCH[1] * 60 ))
  else
    echo "Invalid duration '${duration}'. Use format like 2h or 30m."
    return 1
  fi

  local starts_at ends_at
  starts_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  ends_at=$(date -u -d "+${seconds} seconds" +"%Y-%m-%dT%H:%M:%SZ")

  local response
  response=$(_grafana_api POST "/api/alertmanager/grafana/api/v2/silences" \
    -d "{\"matchers\":[{\"name\":\"severity\",\"value\":\".+\",\"isRegex\":true}],\"startsAt\":\"${starts_at}\",\"endsAt\":\"${ends_at}\",\"comment\":\"Silenced via arcuscmd for ${duration}\",\"createdBy\":\"arcuscmd\"}") || {
    echo "Error: failed to create silence."
    return 1
  }

  local silence_id
  silence_id=$(echo "$response" | python3 -c "import sys,json; print(json.load(sys.stdin)['silenceID'])")

  echo "Alerts silenced for ${duration} (until $(date -d "+${seconds} seconds" +"%H:%M:%S %Z"))."
  echo "Silence ID: ${silence_id}"
  echo "Run './arcuscmd.sh unsilence' to remove."
}

unsilence_alerts() {
  _ensure_grafana_token || return 1

  local silences
  silences=$(_grafana_api GET "/api/alertmanager/grafana/api/v2/silences") || {
    echo "Error: failed to list silences."
    return 1
  }

  local ids
  ids=$(echo "$silences" | python3 -c "
import sys, json
for s in json.load(sys.stdin):
    if s.get('status', {}).get('state') == 'active' and s.get('createdBy') == 'arcuscmd':
        print(s['id'])
")

  if [[ -z "$ids" ]]; then
    echo "No active arcuscmd silences found."
    return 0
  fi

  local count=0
  while IFS= read -r sid; do
    _grafana_api DELETE "/api/alertmanager/grafana/api/v2/silence/${sid}" > /dev/null
    count=$((count + 1))
  done <<< "$ids"

  echo "Removed ${count} silence(s). Alerts are active again."
}
