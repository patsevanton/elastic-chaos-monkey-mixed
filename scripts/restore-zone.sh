#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# shellcheck source=lib-yc.sh
# shellcheck disable=SC1091
source "$ROOT/scripts/lib-yc.sh"

RESTORE_TIMEOUT="${RESTORE_TIMEOUT:-180}"
case "$RESTORE_TIMEOUT" in
  ''|*[!0-9]*|0) echo "RESTORE_TIMEOUT должен быть целым числом секунд больше нуля" >&2; exit 1 ;;
esac

STATE_FILE="$ROOT/.state/zone-isolate.env"
if [ ! -f "$STATE_FILE" ]; then
  echo "нет $STATE_FILE" >&2
  exit 1
fi
METHOD="sg"
ZONE="" ELASTIC_MASTER_NG="" ELASTIC_DATA_NG="" APP_NG="" ELASTIC_MASTER_SG="" ELASTIC_DATA_SG="" APP_SG=""
NLB_TRAEFIK_ID="" NLB_VMINSERT_ID="" NLB_APP_TRAEFIK_ID="" NLB_APP_PUBLIC_ID=""
ISOLATE_NGS="" ISOLATE_NLB_IDS=""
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

DEADLINE=$(( $(date +%s) + RESTORE_TIMEOUT ))
RESTORE_START_EPOCH="$(date +%s)"
log_yc "RESTORE START zone=$ZONE method=$METHOD deadline=$((DEADLINE)) call_timeout=$YC_CALL_TIMEOUT"

# Закрывает isolate-окно в момент фактического восстановления (#78).
# Аннотация isolate start была поставлена в isolate-zone.sh и до этого
# момента оставалась открытой; здесь же фиксируется реальное время конца
# воздействия в chaos-events.tsv для collect-chaos-report.sh.
close_isolate_window() {
  local kind="$1" scope="$2"
  log_chaos_event "$kind" "$ZONE" "$scope" end "$RESTORE_START_EPOCH"
  if [ "$kind" = "nlb" ]; then
    "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: isolate NLB $scope end" nlb isolate "$ZONE" "$scope" end >&2 || echo "annotate: предупреждение, аннотация не записана" >&2
  else
    "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: isolate SG $scope end" sg isolate "$ZONE" "$scope" end >&2 || echo "annotate: предупреждение, аннотация не записана" >&2
  fi
}

sleep_to_deadline_or_interval() {
  local interval="$1" now left
  now="$(date +%s)"
  [ "$now" -lt "$DEADLINE" ] || return 124
  left=$((DEADLINE - now))
  [ "$interval" -gt "$left" ] && interval="$left"
  sleep "$interval"
}

restore_ng_prepare() {
  local ng="$1" sg="$2" op_key="$3"
  local json cur subnets op_id
  json="$(ng_get "$ng")"
  cur="$(ng_sgs "$json")"
  subnets="$(ng_subnets "$json")"
  if [ "$cur" = "$sg" ]; then
    log_yc "RESTORE SKIP $ng sg=$cur уже совпадает с исходным"
    return 0
  fi
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: restore SG $ng start" sg isolate "$ZONE" "$ng" start >&2 || echo "annotate: предупреждение, аннотация не записана" >&2
  op_id="$(ng_submit_async_retry "restore" "$ng" "$subnets" "$sg" "$DEADLINE")"
  state_append "$op_key" "$op_id"
  printf '%s' "$op_id"
}

restore_ng_finish() {
  local ng="$1" want_sg="$2" op_id="$3"
  if [ -n "$op_id" ]; then
    # Новая операция update сама прерывает зависший isolate (YC возвращает
    # старой операции ошибку multiple operations), поэтому старые op не ждём.
    ng_wait_sg "$ng" "$want_sg" "restore $ng" "$DEADLINE" "$op_id"
    "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: restore SG $ng end" sg isolate "$ZONE" "$ng" end >&2 || echo "annotate: предупреждение, аннотация не записана" >&2
  fi
}

# Возвращает 0, если зона ещё числится отключённой в disable_zone_statuses,
# 1 — если уже включена, 2 — если состояние NLB узнать не удалось.
zone_disabled_in_nlb() {
  local id="$1" json res
  json="$(yc_call "nlb get $id" load-balancer network-load-balancer get "$id" --format json 2>/dev/null)" || return 2
  res="$(jq -r --arg z "$ZONE" '
    (.disable_zone_statuses // .disableZoneStatuses // [])
    | any(.[]?; ((.zone // .zone_id // .zoneId) == $z))
  ' <<<"$json" 2>/dev/null)" || return 2
  [ "$res" = "true" ] && return 0
  return 1
}

enable_zone_nlb() {
  local id="$1" out rc status=0 attempt=1 rl_attempt=1
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: restore NLB $id start" nlb isolate "$ZONE" "$id" start >&2 || echo "annotate: предупреждение, аннотация не записана" >&2
  zone_disabled_in_nlb "$id" || status=$?
  if [ "$status" -eq 1 ]; then
    # Зона вернулась сама по --duration или уже включена — это не сбой restore.
    echo "enable-zones $id: зона $ZONE уже включена (disable_zone_statuses)" >&2
  else
    if [ "$status" -eq 2 ]; then
      echo "enable-zones $id: не удалось прочитать disable_zone_statuses, вызываем enable-zones" >&2
    fi
    while :; do
      if [ "$(date +%s)" -ge "$DEADLINE" ]; then
        echo "enable-zones $id: истёк общий дедлайн restore" >&2
        return 124
      fi
      out="$(yc_call "nlb enable $id" load-balancer network-load-balancer enable-zones --id "$id" --zones "$ZONE")" && rc=0 || rc=$?
      if [ "$rc" -eq 0 ]; then
        break
      fi
      if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
        echo "$out" >&2
        return 124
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
        sleep_to_deadline_or_interval 5 || return 124
        continue
      fi
      # YC ограничивает частоту операций на NLB; ждём и повторяем.
      if grep -q "Rate limit exceeded" <<<"$out" && [ "$rl_attempt" -lt 6 ]; then
        echo "enable-zones $id: rate limit, повтор $rl_attempt" >&2
        rl_attempt=$((rl_attempt + 1))
        sleep_to_deadline_or_interval 30 || return 124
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
  "$ROOT/scripts/annotate-grafana.sh" "zone $ZONE: restore NLB $id end" nlb isolate "$ZONE" "$id" end >&2 || echo "annotate: предупреждение, аннотация не записана" >&2
}

if [ "$METHOD" = "sg" ]; then
  if [ -z "$ELASTIC_MASTER_NG" ] || [ -z "$ELASTIC_DATA_NG" ] || [ -z "$APP_NG" ]; then
    echo "state неполный" >&2
    exit 1
  fi
  RESTORE_NGS="${ISOLATE_NGS:-$ELASTIC_MASTER_NG,$ELASTIC_DATA_NG,$APP_NG}"
  declare -A NG_WANT_SG=(
    ["$ELASTIC_MASTER_NG"]="$ELASTIC_MASTER_SG"
    ["$ELASTIC_DATA_NG"]="$ELASTIC_DATA_SG"
    ["$APP_NG"]="$APP_SG"
  )
  declare -A NG_RESTORE_KEY=(
    ["$ELASTIC_MASTER_NG"]=ELASTIC_MASTER_RESTORE_OP
    ["$ELASTIC_DATA_NG"]=ELASTIC_DATA_RESTORE_OP
    ["$APP_NG"]=APP_RESTORE_OP
  )
  declare -A NG_STATE_KEY=(
    ["$ELASTIC_MASTER_NG"]=ELASTIC_MASTER_SG
    ["$ELASTIC_DATA_NG"]=ELASTIC_DATA_SG
    ["$APP_NG"]=APP_SG
  )
  IFS=',' read -r -a NG_LIST <<<"$RESTORE_NGS"
  for ng in "${NG_LIST[@]}"; do
    # Пустой исходный SG — штатный случай: node group создана без явных
    # security_group_ids и использует default SG сети. Проверяем только, что
    # ключ вообще есть в state (иначе state от несовместимой версии).
    if ! grep -q "^${NG_STATE_KEY[$ng]}=" "$STATE_FILE"; then
      echo "state неполный: нет ключа ${NG_STATE_KEY[$ng]} для $ng" >&2
      exit 1
    fi
    close_isolate_window sg "$ng"
  done

  # Запускаем restore выбранных node group асинхронно. Не ждём pending
  # серверные операции isolate: YC сам прерывает их новой операцией update
  # (multiple operations on the same target), а запоздалый isolate не может
  # перекрыть restore, потому что новая операция уже принята после него.
  declare -A NG_ROPS=()
  for ng in "${NG_LIST[@]}"; do
    NG_ROPS["$ng"]="$(restore_ng_prepare "$ng" "${NG_WANT_SG[$ng]}" "${NG_RESTORE_KEY[$ng]}")"
  done
  for ng in "${NG_LIST[@]}"; do
    restore_ng_finish "$ng" "${NG_WANT_SG[$ng]}" "${NG_ROPS[$ng]}"
  done

  # State удаляем только после того, как исходный SG реально применён ко всем
  # выбранным node group; при любом расхождении state остаётся для ручного отката.
  for ng in "${NG_LIST[@]}"; do
    want_sg="${NG_WANT_SG[$ng]}"
    json="$(ng_get "$ng")"
    got_sg="$(ng_sgs "$json")"
    if [ "$got_sg" != "$want_sg" ]; then
      log_yc "VERIFY FAILED restore $ng sg=$got_sg expected=$want_sg status=$(ng_status "$json")"
      echo "restore $ng: SG=$got_sg, ожидался $want_sg (status=$(ng_status "$json")); state сохранён" >&2
      exit 1
    fi
    log_yc "VERIFY OK restore $ng sg=$got_sg status=$(ng_status "$json")"
  done
else
  if [ -z "$NLB_TRAEFIK_ID" ] || [ -z "$NLB_VMINSERT_ID" ] \
     || [ -z "$NLB_APP_TRAEFIK_ID" ] || [ -z "$NLB_APP_PUBLIC_ID" ]; then
    echo "state неполный: нет id NLB" >&2
    exit 1
  fi
  RESTORE_NLBS="${ISOLATE_NLB_IDS:-$NLB_TRAEFIK_ID,$NLB_VMINSERT_ID,$NLB_APP_TRAEFIK_ID,$NLB_APP_PUBLIC_ID}"
  IFS=',' read -r -a NLB_LIST <<<"$RESTORE_NLBS"
  for id in "${NLB_LIST[@]}"; do
    close_isolate_window nlb "$id"
  done
  pids=()
  for id in "${NLB_LIST[@]}"; do
    enable_zone_nlb "$id" & pids+=("$!")
  done
  fail=0
  for p in "${pids[@]}"; do
    if ! wait "$p"; then fail=1; fi
  done
  if [ "$fail" -ne 0 ]; then
    echo "enable-zones на одном или нескольких NLB не удался; state сохранён" >&2
    exit 1
  fi
  for id in "${NLB_LIST[@]}"; do
    status=0
    zone_disabled_in_nlb "$id" || status=$?
    if [ "$status" -ne 1 ]; then
      log_yc "VERIFY FAILED restore NLB $id status=$status"
      echo "restore NLB $id: зона всё ещё отключена или статус не прочитан (status=$status); state сохранён" >&2
      exit 1
    fi
    log_yc "VERIFY OK restore NLB $id enabled"
  done
fi
rm -f "$STATE_FILE"
log_yc "RESTORE DONE zone=$ZONE method=$METHOD"
echo "zone $ZONE restored ($METHOD)"
