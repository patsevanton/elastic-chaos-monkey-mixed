#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# shellcheck source=lib-yc.sh
# shellcheck disable=SC1091
source "$ROOT/scripts/lib-yc.sh"

usage() {
  cat >&2 <<USAGE
usage: isolate-zone.sh ru-central1-a [--method sg|nlb-disable] [--nlb-hold СЕКУНД]
  --method sg          пустой security group на node group зоны (по умолчанию)
  --method nlb-disable disable-zones на всех четырёх NLB стенда
  --nlb-hold СЕКУНД   на сколько секунд (180 по умолчанию) NLB сами включат зону,
                       если restore не успел; округляется вверх до минут

Таймауты (переменные окружения, секунды):
  YC_CALL_TIMEOUT      таймаут одного вызова yc (по умолчанию 60)
  ISOLATE_TIMEOUT      общий предел изоляции (по умолчанию 180)
  YC_POLL_INTERVAL     интервал опроса operation get (по умолчанию 5)
USAGE
}

ZONE=""
METHOD="sg"
NLB_HOLD="${NLB_HOLD:-180}"
ISOLATE_TIMEOUT="${ISOLATE_TIMEOUT:-180}"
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
case "$ISOLATE_TIMEOUT" in
  ''|*[!0-9]*|0) echo "ISOLATE_TIMEOUT должен быть целым числом секунд больше нуля" >&2; exit 1 ;;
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

nlb_id_by_ip() {
  local out
  out="$(yc_call "nlb list" load-balancer network-load-balancer list --format json)"
  jq -r --arg ip "$1" '[.[] | select(any(.listeners[]?; .address == $ip))][0].id // empty' <<<"$out"
}

ISOLATED_OK=0
pids=()
kill_tree() {
  local p="$1" c
  for c in $(pgrep -P "$p" 2>/dev/null || true); do
    kill_tree "$c"
  done
  kill -TERM "$p" 2>/dev/null || true
}
rollback_on_error() {
  local rc=$? p
  if [ "$rc" -ne 0 ] && [ "${ISOLATED_OK:-0}" -ne 1 ] && [ -f "$STATE_FILE" ]; then
    echo "изоляция не завершена (код $rc), откатываем зону через restore-zone.sh" >&2
    # Не даём фоновым yc дописать изменение поверх отката: гасим всё дерево
    # процессов (подоболочку, timeout и дочерний yc/annotate-grafana), затем ждём.
    for p in "${pids[@]}"; do
      kill_tree "$p"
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

DEADLINE=$(( $(date +%s) + ISOLATE_TIMEOUT ))
log_yc "ISOLATE START zone=$ZONE method=$METHOD deadline=$((DEADLINE)) call_timeout=$YC_CALL_TIMEOUT"

if [ "$METHOD" = "sg" ]; then
  MASTER_NG="elastic-master-${SUFFIX}"
  DATA_NG="elastic-data-${SUFFIX}"
  APP_NG="app-${SUFFIX}"
  MASTER_JSON="$(ng_get "$MASTER_NG")"
  DATA_JSON="$(ng_get "$DATA_NG")"
  APP_JSON="$(ng_get "$APP_NG")"
  MASTER_SG="$(ng_sgs "$MASTER_JSON")"
  DATA_SG="$(ng_sgs "$DATA_JSON")"
  APP_SG="$(ng_sgs "$APP_JSON")"
  MASTER_SUBNETS="$(ng_subnets "$MASTER_JSON")"
  DATA_SUBNETS="$(ng_subnets "$DATA_JSON")"
  APP_SUBNETS="$(ng_subnets "$APP_JSON")"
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
  TRAEFIK_IP="$(timeout "${YC_CALL_TIMEOUT}s" kubectl --context elastic -n traefik get svc traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
  VMINSERT_IP="$(timeout "${YC_CALL_TIMEOUT}s" kubectl --context app -n vmks get svc vminsert-nlb -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
  TRAEFIK_APP_IP="$(timeout "${YC_CALL_TIMEOUT}s" kubectl --context app -n traefik get svc traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
  TRAEFIK_APP_PUBLIC_IP="$(timeout "${YC_CALL_TIMEOUT}s" kubectl --context app -n traefik get svc traefik-public -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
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

sleep_to_deadline_or_interval() {
  local interval="$1" now left
  now="$(date +%s)"
  [ "$now" -lt "$DEADLINE" ] || return 124
  left=$((DEADLINE - now))
  [ "$interval" -gt "$left" ] && interval="$left"
  sleep "$interval"
}

apply_isolation_sg() {
  local ng="$1" subnets="$2" op_key="$3" op_id=""
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: isolate SG $ng start" sg isolate "$ZONE" "$ng" start >&2 || echo "annotate: предупреждение, аннотация не записана" >&2
  op_id="$(ng_submit_async_retry "isolate" "$ng" "$subnets" "$SG_ID" "$DEADLINE")" || return $?
  if [ -z "$op_id" ] || [ "$op_id" = "null" ]; then
    echo "isolate $ng: yc не вернул id операции" >&2
    return 1
  fi
  state_append "$op_key" "$op_id"
  printf '%s' "$op_id"
}

disable_zone_nlb() {
  local id="$1" out rc attempt=1 rl_attempt=1
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: isolate NLB $id start" nlb isolate "$ZONE" "$id" start >&2 || echo "annotate: предупреждение, аннотация не записана" >&2
  while :; do
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then
      echo "disable-zones $id: истёк общий дедлайн изоляции" >&2
      return 124
    fi
    out="$(yc_call "nlb disable $id" load-balancer network-load-balancer disable-zones \
      --id "$id" --zones "$ZONE" --duration "${HOLD_MIN}m")" && rc=0 || rc=$?
    if [ "$rc" -eq 0 ]; then
      break
    fi
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
      echo "$out" >&2
      return 124
    fi
    # NLB кластера app делят один target group, поэтому параллельный
    # disable-zones на двух из них может прийти, пока операция первого ещё
    # идёт. Это не отказ: повторяем после завершения чужой операции.
    if grep -q "Operation conflicts with running operation" <<<"$out" && [ "$attempt" -lt 12 ]; then
      echo "disable-zones $id: конфликт с операцией, повтор $attempt" >&2
      attempt=$((attempt + 1))
      sleep_to_deadline_or_interval 5 || return 124
      continue
    fi
    # YC ограничивает частоту disable-zones на NLB; ждём и повторяем.
    if grep -q "Rate limit exceeded" <<<"$out" && [ "$rl_attempt" -lt 6 ]; then
      echo "disable-zones $id: rate limit, повтор $rl_attempt" >&2
      rl_attempt=$((rl_attempt + 1))
      sleep_to_deadline_or_interval 30 || return 124
      continue
    fi
    echo "$out" >&2
    return 1
  done
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: isolate NLB $id end" nlb isolate "$ZONE" "$id" end >&2 || echo "annotate: предупреждение, аннотация не записана" >&2
}

if [ "$METHOD" = "sg" ]; then
  echo "isolate $ZONE method=sg sg=$SG_ID ng=$MASTER_NG,$DATA_NG,$APP_NG"
  # Асинхронные update возвращают id операции сразу; серверные операции трёх
  # node group идут параллельно, дальше их статус опрашивается с таймаутом.
  MASTER_OP="$(apply_isolation_sg "$MASTER_NG" "$MASTER_SUBNETS" ELASTIC_MASTER_ISOLATE_OP)"
  DATA_OP="$(apply_isolation_sg "$DATA_NG" "$DATA_SUBNETS" ELASTIC_DATA_ISOLATE_OP)"
  APP_OP="$(apply_isolation_sg "$APP_NG" "$APP_SUBNETS" APP_ISOLATE_OP)"
  # Серверная операция update при изоляции остаётся pending (node group
  # RECONCILING), пока пустой SG не вернут; поэтому изоляция считается
  # завершённой, когда node-group get подтверждает SG на всех трёх группах.
  ng_wait_sg "$MASTER_NG" "$SG_ID" "isolate $MASTER_NG" "$DEADLINE" "$MASTER_OP"
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: isolate SG $MASTER_NG end" sg isolate "$ZONE" "$MASTER_NG" end >&2 || echo "annotate: предупреждение, аннотация не записана" >&2
  ng_wait_sg "$DATA_NG" "$SG_ID" "isolate $DATA_NG" "$DEADLINE" "$DATA_OP"
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: isolate SG $DATA_NG end" sg isolate "$ZONE" "$DATA_NG" end >&2 || echo "annotate: предупреждение, аннотация не записана" >&2
  ng_wait_sg "$APP_NG" "$SG_ID" "isolate $APP_NG" "$DEADLINE" "$APP_OP"
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: isolate SG $APP_NG end" sg isolate "$ZONE" "$APP_NG" end >&2 || echo "annotate: предупреждение, аннотация не записана" >&2
  log_yc "VERIFY isolate $MASTER_NG,$DATA_NG,$APP_NG sg=$SG_ID"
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
  pids=()
  if [ "$fail" -ne 0 ]; then
    echo "disable-zones на одном или нескольких NLB не удался" >&2
    exit 1
  fi
fi
ISOLATED_OK=1
log_yc "ISOLATE DONE zone=$ZONE method=$METHOD"
echo "zone $ZONE isolated ($METHOD)"
