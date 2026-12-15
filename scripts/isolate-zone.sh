#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

usage() {
  cat >&2 <<USAGE
usage: isolate-zone.sh ru-central1-a [--method sg|nlb-disable] [--nlb-hold СЕКУНД]
  --method sg          пустой security group на node group зоны (по умолчанию)
  --method nlb-disable disable-zones на всех четырёх NLB стенда
  --nlb-hold СЕКУНД   на сколько секунд (180 по умолчанию) NLB сами включат зону,
                       если restore не успел; округляется вверх до минут
USAGE
}

ZONE=""
METHOD="sg"
NLB_HOLD="${NLB_HOLD:-180}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --method)
      [ "$#" -ge 2 ] || { echo "нужен аргумент у --method" >&2; exit 1; }
      METHOD="$2"; shift 2 ;;
    --method=*)
      METHOD="${1#*=}"; shift ;;
    --nlb-hold)
      [ "$#" -ge 2 ] || { echo "нужен аргумент у --nlb-hold" >&2; exit 1; }
      NLB_HOLD="$2"; shift 2 ;;
    --nlb-hold=*)
      NLB_HOLD="${1#*=}"; shift ;;
    -h|--help)
      usage; exit 0 ;;
    ru-central1-*)
      if [ -n "$ZONE" ]; then echo "зона указана дважды" >&2; exit 1; fi
      ZONE="$1"; shift ;;
    *)
      echo "неизвестный аргумент: $1" >&2; usage; exit 1 ;;
  esac
done
[ -n "$ZONE" ] || { usage; exit 1; }
case "$ZONE" in
  ru-central1-a) SUFFIX=a ;;
  *) echo "изолируем только ru-central1-a, а не $ZONE" >&2; exit 1 ;;
esac
case "$METHOD" in
  sg|nlb-disable) ;;
  *) echo "метод только sg или nlb-disable, а не $METHOD" >&2; exit 1 ;;
esac
case "$NLB_HOLD" in
  ''|*[!0-9]*|0) echo "--nlb-hold должен быть целым числом секунд больше нуля" >&2; exit 1 ;;
esac
HOLD_MIN=$(( (NLB_HOLD + 59) / 60 ))
[ "$HOLD_MIN" -lt 1 ] && HOLD_MIN=1
# yc принимает --duration от 1m до 72h.
[ "$HOLD_MIN" -gt 4320 ] && HOLD_MIN=4320

STATE_FILE="$ROOT/.state/zone-isolate.env"
mkdir -p "$ROOT/.state"
if [ -f "$STATE_FILE" ]; then
  echo "уже есть $STATE_FILE" >&2
  exit 1
fi

ng_json() { yc managed-kubernetes node-group get "$1" --format json; }
sg_of() { jq -r '.node_template.network_interface_specs[0].security_group_ids // [] | join(",")' <<<"$1"; }
subnets_of() { jq -r '.node_template.network_interface_specs[0].subnet_ids // [] | join(",")' <<<"$1"; }
nlb_id_by_ip() {
  yc load-balancer network-load-balancer list --format json \
    | jq -r --arg ip "$1" '[.[] | select(any(.listeners[]?; .address == $ip))][0].id // empty'
}

ISOLATED_OK=0
pids=()
rollback_on_error() {
  local rc=$? p
  if [ "$rc" -ne 0 ] && [ "${ISOLATED_OK:-0}" -ne 1 ] && [ -f "$STATE_FILE" ]; then
    echo "изоляция не завершена (код $rc), откатываем зону через restore-zone.sh" >&2
    # Не даём фоновым yc дописать изменение поверх отката: гасим и
    # подоболочку, и её дочерний yc/annotate-grafana, затем ждём.
    for p in "${pids[@]}"; do
      if kill -0 "$p" 2>/dev/null; then
        pkill -TERM -P "$p" 2>/dev/null || true
        kill -TERM "$p" 2>/dev/null || true
      fi
      wait "$p" 2>/dev/null || true
    done
    pids=()
    if "$ROOT/scripts/restore-zone.sh"; then
      echo "зона восстановлена, state очищен" >&2
    else
      echo "откат не удался — state $STATE_FILE сохранён для ручного восстановления" >&2
    fi
  fi
}
trap rollback_on_error EXIT
trap 'exit 130' INT TERM

if [ "$METHOD" = "sg" ]; then
  MASTER_NG="elastic-master-${SUFFIX}"
  DATA_NG="elastic-data-${SUFFIX}"
  APP_NG="app-${SUFFIX}"
  MASTER_JSON="$(ng_json "$MASTER_NG")"
  DATA_JSON="$(ng_json "$DATA_NG")"
  APP_JSON="$(ng_json "$APP_NG")"
  MASTER_SG="$(sg_of "$MASTER_JSON")"
  DATA_SG="$(sg_of "$DATA_JSON")"
  APP_SG="$(sg_of "$APP_JSON")"
  MASTER_SUBNETS="$(subnets_of "$MASTER_JSON")"
  DATA_SUBNETS="$(subnets_of "$DATA_JSON")"
  APP_SUBNETS="$(subnets_of "$APP_JSON")"
  SG_ID="$(terraform -chdir=terraform output -raw zone_isolation_sg_id)"

  cat > "$STATE_FILE" <<STATE
METHOD=$METHOD
ZONE=$ZONE
ELASTIC_MASTER_NG=$MASTER_NG
ELASTIC_DATA_NG=$DATA_NG
APP_NG=$APP_NG
ELASTIC_MASTER_SG=$MASTER_SG
ELASTIC_DATA_SG=$DATA_SG
APP_SG=$APP_SG
STATE
else
  TRAEFIK_IP="$(kubectl --context elastic -n traefik get svc traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
  VMINSERT_IP="$(kubectl --context app -n vmks get svc vminsert-nlb -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
  TRAEFIK_APP_IP="$(kubectl --context app -n traefik get svc traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
  TRAEFIK_APP_PUBLIC_IP="$(kubectl --context app -n traefik get svc traefik-public -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
  NLB_TRAEFIK_ID="$(nlb_id_by_ip "$TRAEFIK_IP")"
  NLB_VMINSERT_ID="$(nlb_id_by_ip "$VMINSERT_IP")"
  NLB_APP_TRAEFIK_ID="$(nlb_id_by_ip "$TRAEFIK_APP_IP")"
  NLB_APP_PUBLIC_ID="$(nlb_id_by_ip "$TRAEFIK_APP_PUBLIC_IP")"
  if [ -z "$NLB_TRAEFIK_ID" ] || [ -z "$NLB_VMINSERT_ID" ] \
     || [ -z "$NLB_APP_TRAEFIK_ID" ] || [ -z "$NLB_APP_PUBLIC_ID" ]; then
    echo "не нашли NLB traefik=$NLB_TRAEFIK_ID vminsert=$NLB_VMINSERT_ID app-traefik=$NLB_APP_TRAEFIK_ID app-public=$NLB_APP_PUBLIC_ID" >&2
    exit 1
  fi

  cat > "$STATE_FILE" <<STATE
METHOD=$METHOD
ZONE=$ZONE
NLB_TRAEFIK_ID=$NLB_TRAEFIK_ID
NLB_VMINSERT_ID=$NLB_VMINSERT_ID
NLB_APP_TRAEFIK_ID=$NLB_APP_TRAEFIK_ID
NLB_APP_PUBLIC_ID=$NLB_APP_PUBLIC_ID
STATE
fi

apply_isolation_sg() {
  local ng="$1" subnets="$2" sg="$3"
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: isolate SG $ng start" sg isolate "$ZONE" "$ng" start
  yc managed-kubernetes node-group update "$ng" --network-interface "subnets=${subnets},security-group-ids=[${sg}]"
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: isolate SG $ng end" sg isolate "$ZONE" "$ng" end
}

disable_zone_nlb() {
  local id="$1" out rc attempt=1 rl_attempt=1
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: isolate NLB $id start" nlb isolate "$ZONE" "$id" start
  while :; do
    out="$(yc load-balancer network-load-balancer disable-zones \
      --id "$id" --zones "$ZONE" --duration "${HOLD_MIN}m" 2>&1)" && rc=0 || rc=$?
    if [ "$rc" -eq 0 ]; then
      break
    fi
    # NLB кластера app делят один target group, поэтому параллельный
    # disable-zones на двух из них может прийти, пока операция первого ещё
    # идёт. Это не отказ: повторяем после завершения чужой операции.
    if grep -q "Operation conflicts with running operation" <<<"$out" && [ "$attempt" -lt 12 ]; then
      echo "disable-zones $id: конфликт с операцией, повтор $attempt" >&2
      attempt=$((attempt + 1))
      sleep 5
      continue
    fi
    # YC ограничивает частоту disable-zones на NLB; ждём и повторяем.
    if grep -q "Rate limit exceeded" <<<"$out" && [ "$rl_attempt" -lt 6 ]; then
      echo "disable-zones $id: rate limit, повтор $rl_attempt" >&2
      rl_attempt=$((rl_attempt + 1))
      sleep 30
      continue
    fi
    echo "$out" >&2
    return 1
  done
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: isolate NLB $id end" nlb isolate "$ZONE" "$id" end
}

if [ "$METHOD" = "sg" ]; then
  echo "isolate $ZONE method=sg sg=$SG_ID ng=$MASTER_NG,$DATA_NG,$APP_NG"
  pids=()
  apply_isolation_sg "$MASTER_NG" "$MASTER_SUBNETS" "$SG_ID" & pids+=("$!")
  apply_isolation_sg "$DATA_NG" "$DATA_SUBNETS" "$SG_ID" & pids+=("$!")
  apply_isolation_sg "$APP_NG" "$APP_SUBNETS" "$SG_ID" & pids+=("$!")
  fail=0
  for p in "${pids[@]}"; do
    if ! wait "$p"; then fail=1; fi
  done
  if [ "$fail" -ne 0 ]; then
    echo "один или несколько node-group update не удались" >&2
    exit 1
  fi
else
  echo "isolate $ZONE method=nlb-disable hold=${HOLD_MIN}m nlb=$NLB_TRAEFIK_ID,$NLB_VMINSERT_ID,$NLB_APP_TRAEFIK_ID,$NLB_APP_PUBLIC_ID"
  pids=()
  disable_zone_nlb "$NLB_TRAEFIK_ID" & pids+=("$!")
  disable_zone_nlb "$NLB_VMINSERT_ID" & pids+=("$!")
  disable_zone_nlb "$NLB_APP_TRAEFIK_ID" & pids+=("$!")
  disable_zone_nlb "$NLB_APP_PUBLIC_ID" & pids+=("$!")
  fail=0
  for p in "${pids[@]}"; do
    if ! wait "$p"; then fail=1; fi
  done
  if [ "$fail" -ne 0 ]; then
    echo "disable-zones на одном или нескольких NLB не удался" >&2
    exit 1
  fi
fi
ISOLATED_OK=1
echo "zone $ZONE isolated ($METHOD)"
