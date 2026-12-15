#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
STATE_FILE="$ROOT/.state/zone-isolate.env"
if [ ! -f "$STATE_FILE" ]; then
  echo "нет $STATE_FILE" >&2
  exit 1
fi
METHOD="sg"
ZONE="" ELASTIC_MASTER_NG="" ELASTIC_DATA_NG="" APP_NG="" ELASTIC_MASTER_SG="" ELASTIC_DATA_SG="" APP_SG=""
NLB_TRAEFIK_ID="" NLB_VMINSERT_ID="" NLB_APP_TRAEFIK_ID="" NLB_APP_PUBLIC_ID=""
# shellcheck disable=SC1090
source "$STATE_FILE"
METHOD="${METHOD:-sg}"
if [ -z "$ZONE" ]; then
  echo "state неполный" >&2
  exit 1
fi
if [ "$ZONE" != "ru-central1-a" ]; then
  echo "восстанавливаем только ru-central1-a, а не $ZONE" >&2
  exit 1
fi
case "$METHOD" in
  sg|nlb-disable) ;;
  *) echo "неизвестный метод в state: $METHOD" >&2; exit 1 ;;
esac

restore_ng() {
  local ng="$1" sg="$2"
  local subnets
  subnets="$(yc managed-kubernetes node-group get "$ng" --format json | jq -r '.node_template.network_interface_specs[0].subnet_ids // [] | join(",")')"
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: restore SG $ng start" sg isolate "$ZONE" "$ng" start
  if [ -n "$sg" ]; then
    yc managed-kubernetes node-group update "$ng" --network-interface "subnets=${subnets},security-group-ids=[${sg}]"
  else
    yc managed-kubernetes node-group update "$ng" --network-interface "subnets=${subnets}"
  fi
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: restore SG $ng end" sg isolate "$ZONE" "$ng" end
}

# Возвращает 0, если зона ещё числится отключённой в disable_zone_statuses,
# 1 — если уже включена, 2 — если состояние NLB узнать не удалось.
zone_disabled_in_nlb() {
  local id="$1" json res
  json="$(yc load-balancer network-load-balancer get "$id" --format json 2>/dev/null)" || return 2
  res="$(jq -r --arg z "$ZONE" '
    (.disable_zone_statuses // .disableZoneStatuses // [])
    | any(.[]?; ((.zone // .zone_id // .zoneId) == $z))
  ' <<<"$json" 2>/dev/null)" || return 2
  [ "$res" = "true" ] && return 0
  return 1
}

enable_zone_nlb() {
  local id="$1" out rc status=0 attempt=1 rl_attempt=1
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: restore NLB $id start" nlb isolate "$ZONE" "$id" start
  zone_disabled_in_nlb "$id" || status=$?
  if [ "$status" -eq 1 ]; then
    # Зона вернулась сама по --duration или уже включена — это не сбой restore.
    echo "enable-zones $id: зона $ZONE уже включена (disable_zone_statuses)" >&2
  else
    if [ "$status" -eq 2 ]; then
      echo "enable-zones $id: не удалось прочитать disable_zone_statuses, вызываем enable-zones" >&2
    fi
    while :; do
      out="$(yc load-balancer network-load-balancer enable-zones --id "$id" --zones "$ZONE" 2>&1)" && rc=0 || rc=$?
      if [ "$rc" -eq 0 ]; then
        break
      fi
      # yc 1.32.0 на уже включённой зоне возвращает Empty вместо ответа операции.
      if grep -q "unexpected response type: google.protobuf.Empty" <<<"$out"; then
        echo "enable-zones $id: зона $ZONE уже включена (no-op yc)" >&2
        break
      fi
      # NLB кластера app делят один target group: параллельный enable-zones
      # может упереться в ещё идущую операцию соседнего NLB. Повторяем.
      if grep -q "Operation conflicts with running operation" <<<"$out" && [ "$attempt" -lt 12 ]; then
        echo "enable-zones $id: конфликт с операцией, повтор $attempt" >&2
        attempt=$((attempt + 1))
        sleep 5
        continue
      fi
      # YC ограничивает частоту операций на NLB; ждём и повторяем.
      if grep -q "Rate limit exceeded" <<<"$out" && [ "$rl_attempt" -lt 6 ]; then
        echo "enable-zones $id: rate limit, повтор $rl_attempt" >&2
        rl_attempt=$((rl_attempt + 1))
        sleep 30
        continue
      fi
      local now=0
      zone_disabled_in_nlb "$id" || now=$?
      if [ "$now" -eq 1 ]; then
        echo "enable-zones $id: зона $ZONE уже включена" >&2
        break
      fi
      echo "$out" >&2
      return 1
    done
  fi
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: restore NLB $id end" nlb isolate "$ZONE" "$id" end
}

if [ "$METHOD" = "sg" ]; then
  if [ -z "$ELASTIC_MASTER_NG" ] || [ -z "$ELASTIC_DATA_NG" ] || [ -z "$APP_NG" ]; then
    echo "state неполный" >&2
    exit 1
  fi
  pids=()
  restore_ng "$ELASTIC_MASTER_NG" "$ELASTIC_MASTER_SG" & pids+=("$!")
  restore_ng "$ELASTIC_DATA_NG" "$ELASTIC_DATA_SG" & pids+=("$!")
  restore_ng "$APP_NG" "$APP_SG" & pids+=("$!")
  fail=0
  for p in "${pids[@]}"; do
    if ! wait "$p"; then fail=1; fi
  done
  if [ "$fail" -ne 0 ]; then
    echo "один или несколько node-group update не удались" >&2
    exit 1
  fi
else
  if [ -z "$NLB_TRAEFIK_ID" ] || [ -z "$NLB_VMINSERT_ID" ] \
     || [ -z "$NLB_APP_TRAEFIK_ID" ] || [ -z "$NLB_APP_PUBLIC_ID" ]; then
    echo "state неполный: нет id NLB" >&2
    exit 1
  fi
  pids=()
  enable_zone_nlb "$NLB_TRAEFIK_ID" & pids+=("$!")
  enable_zone_nlb "$NLB_VMINSERT_ID" & pids+=("$!")
  enable_zone_nlb "$NLB_APP_TRAEFIK_ID" & pids+=("$!")
  enable_zone_nlb "$NLB_APP_PUBLIC_ID" & pids+=("$!")
  fail=0
  for p in "${pids[@]}"; do
    if ! wait "$p"; then fail=1; fi
  done
  if [ "$fail" -ne 0 ]; then
    echo "enable-zones на одном или нескольких NLB не удался" >&2
    exit 1
  fi
fi
rm -f "$STATE_FILE"
echo "zone $ZONE restored ($METHOD)"
