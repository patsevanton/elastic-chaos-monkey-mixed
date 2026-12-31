#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
TEXT="${1:?usage: annotate-grafana.sh <text> [tag...]}"
shift
TAGS_JSON="$(printf '%s\n' "$@" | jq -R . | jq -s .)"

GRAFANA_URL="${GRAFANA_URL:-$(terraform -chdir=terraform output -raw grafana_url)}"
GRAFANA_USER="admin"
GRAFANA_PASSWORD="$(kubectl --context app -n vmks get secret vmks-grafana -o jsonpath='{.data.admin-password}' | base64 -d)"

PAYLOAD="$(jq -n \
  --arg text "$TEXT" \
  --argjson tags "$TAGS_JSON" \
  --argjson time "$(( $(date +%s) * 1000 ))" \
  '{text: $text, tags: $tags, time: $time}')"

# При SG-изоляции зоны a публичный NLB app и Grafana за Traefik могут
# отдавать запросы в недоступную зону a. Поэтому пишем аннотацию через
# port-forward к поду Grafana в зоне d/f: API кластера и её нода доступны.
PF_PID=""
PF_LOG=""
cleanup() {
  if [ -n "$PF_PID" ]; then
    kill "$PF_PID" 2>/dev/null || true
    wait "$PF_PID" 2>/dev/null || true
  fi
  [ -z "$PF_LOG" ] || rm -f "$PF_LOG"
}
trap cleanup EXIT

POD=""
if command -v kubectl >/dev/null 2>&1; then
  POD="$(kubectl --context app -n vmks get pods -l app.kubernetes.io/name=grafana -o json 2>/dev/null \
    | jq -r '.items[]
        | select((.status.phase // "") == "Running")
        | select(([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) > 0)
        | select(.spec.nodeName | test("^rc1[df]-"))
        | .metadata.name' 2>/dev/null | head -n1 || true)"
fi

API_URL="$GRAFANA_URL"
if [ -n "$POD" ]; then
  for _try in 1 2 3; do
    PORT=$(( 20000 + RANDOM % 20000 ))
    PF_LOG="$(mktemp "${TMPDIR:-/tmp}/annotate-pf-XXXXXX.log")"
    kubectl --context app -n vmks port-forward --address 127.0.0.1 "pod/$POD" "$PORT:3000" >"$PF_LOG" 2>&1 &
    PF_PID=$!
    ready=0
    for _i in $(seq 1 40); do
      kill -0 "$PF_PID" 2>/dev/null || break
      if curl -fsS --max-time 2 "http://127.0.0.1:$PORT/api/health" >/dev/null 2>&1; then
        ready=1
        break
      fi
      sleep 0.25
    done
    if [ "$ready" -eq 1 ]; then
      API_URL="http://127.0.0.1:$PORT"
      break
    fi
    kill "$PF_PID" 2>/dev/null || true
    wait "$PF_PID" 2>/dev/null || true
    PF_PID=""
    rm -f "$PF_LOG"
    PF_LOG=""
  done
fi

post_annotation() {
  curl -fsS --max-time 15 -u "${GRAFANA_USER}:${GRAFANA_PASSWORD}" \
    -H 'Content-Type: application/json' \
    -X POST "${1}/api/annotations" -d "$PAYLOAD" >/dev/null
}

if ! post_annotation "$API_URL"; then
  if [ "$API_URL" != "$GRAFANA_URL" ]; then
    echo "annotate: port-forward не сработал, пробуем $GRAFANA_URL" >&2
    API_URL="$GRAFANA_URL"
  fi
  for attempt in 1 2 3; do
    if post_annotation "$API_URL"; then
      break
    fi
    if [ "$attempt" -ge 3 ]; then
      echo "annotate: не удалось за 3 попыток ($TEXT)" >&2
      exit 1
    fi
    echo "annotate: попытка $attempt не удалась, повтор через 2s" >&2
    sleep 2
  done
fi
echo "annotation: $TEXT"
