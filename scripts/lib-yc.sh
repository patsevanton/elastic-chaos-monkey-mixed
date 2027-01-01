#!/usr/bin/env bash
# Общие обёртки над yc для isolate-zone.sh и restore-zone.sh:
# - таймаут на каждый вызов yc (YC_CALL_TIMEOUT, секунд);
# - общий дедлайн операции (ISOLATE_TIMEOUT / RESTORE_TIMEOUT, секунд);
# - журнал времени, команд, id/статуса операций и вывода CLI (.state/yc-calls.log);
# - ожидание серверной операции YC по id через --async и operation get;
# - ожидание фактического применения SG на node group (источник истины —
#   node-group get, а не done серверной операции: при изоляции операция
#   остаётся pending, пока SG не вернут).

YC_CALL_TIMEOUT="${YC_CALL_TIMEOUT:-60}"
YC_POLL_INTERVAL="${YC_POLL_INTERVAL:-5}"
YC_LOG="${YC_LOG:-$ROOT/.state/yc-calls.log}"
CHAOS_EVENTS_FILE="${CHAOS_EVENTS_FILE:-$ROOT/.state/chaos-events.tsv}"

case "$YC_CALL_TIMEOUT" in
  ''|*[!0-9]*|0) echo "YC_CALL_TIMEOUT должен быть целым числом секунд больше нуля" >&2; exit 1 ;;
esac
case "$YC_POLL_INTERVAL" in
  ''|*[!0-9]*|0) echo "YC_POLL_INTERVAL должен быть целым числом секунд больше нуля" >&2; exit 1 ;;
esac
mkdir -p "$(dirname "$YC_LOG")" "$ROOT/.state"

log_yc() {
  printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >> "$YC_LOG"
}

# Журнал фактических интервалов воздействия для отчёта (#78).
# Строки: epoch<TAB>kind<TAB>zone<TAB>scope<TAB>phase<TAB>iso_time,
# phase = start|end. collect-chaos-report.sh строит окно event по паре
# start/end из этого файла, а аннотации Grafana остаются для навигации.
log_chaos_event() {
  local kind="$1" zone="$2" scope="$3" phase="$4" epoch="${5:-$(date +%s)}"
  mkdir -p "$(dirname "$CHAOS_EVENTS_FILE")"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$epoch" "$kind" "$zone" "$scope" "$phase" "$(date -u -d "@$epoch" +%FT%TZ)" \
    >> "$CHAOS_EVENTS_FILE"
}

# yc_call <метка> <аргументы yc...>
# Вывод команды (stdout+stderr) возвращается в stdout, код — в код возврата.
# Таймаут ограничивает только один вызов CLI: серверная операция YC после
# таймаута может продолжаться, её id и статус остаются в журнале.
yc_call() {
  local label="$1"; shift
  local out rc t0 t1
  t0="$(date +%s%3N)"
  log_yc "START $label: yc $*"
  if out="$(timeout --kill-after=5 "${YC_CALL_TIMEOUT}s" yc "$@" 2>&1)"; then
    rc=0
  else
    rc=$?
  fi
  t1="$(date +%s%3N)"
  log_yc "END $label rc=$rc ms=$((t1 - t0)): $out"
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    echo "yc: таймаут ${YC_CALL_TIMEOUT}s в вызове: $label" >&2
  fi
  printf '%s' "$out"
  return "$rc"
}

ng_get() {
  local ng="$1"
  yc_call "node-group get $ng" managed-kubernetes node-group get "$ng" --format json
}

ng_subnets() {
  jq -r '.node_template.network_interface_specs[0].subnet_ids // [] | join(",")' <<<"$1"
}

ng_sgs() {
  jq -r '.node_template.network_interface_specs[0].security_group_ids // [] | join(",")' <<<"$1"
}

ng_status() {
  jq -r '.status // empty' <<<"$1"
}

# Запускает обновление node group асинхронно и печатает id серверной операции.
# Синхронный yc ... update может висеть, ожидая операцию; --async возвращает id
# сразу, дальше статус опрашивается с таймаутом на каждый вызов operation get.
ng_update_async() {
  local label="$1" ng="$2" subnets="$3" sgs="$4"
  local iface out rc id
  iface="subnets=${subnets}"
  if [ -n "$sgs" ]; then
    iface+=",security-group-ids=[${sgs}]"
  fi
  if out="$(yc_call "$label submit $ng" managed-kubernetes node-group update "$ng" \
    --network-interface "$iface" --async --format json)"; then
    rc=0
  else
    rc=$?
    printf '%s' "$out"
    return "$rc"
  fi
  if id="$(jq -r '.id // empty' <<<"$out" 2>/dev/null)"; then
    printf '%s' "$id"
  else
    printf '%s' "$out"
    return 1
  fi
}

# Ждёт завершения операции по id до дедлайна (epoch-секунды).
# allow_error=1: терминальная операция с ошибкой считается завершённой
# (нужно restore, чтобы не блокироваться на упавшем isolate/restore).
yc_op_wait() {
  local id="$1" label="$2" deadline="$3" allow_error="${4:-0}"
  local out op_done err now sleep_for
  while :; do
    now="$(date +%s)"
    if [ "$now" -ge "$deadline" ]; then
      log_yc "OP_TIMEOUT $label op=$id deadline=$deadline"
      echo "операция $label (op=$id) не завершилась до дедлайна" >&2
      return 124
    fi
    if ! out="$(yc_call "operation get $label $id" operation get "$id" --format json)"; then
      echo "$out" >&2
      return 1
    fi
    op_done="$(jq -r '.done // false' <<<"$out" 2>/dev/null || echo false)"
    if [ "$op_done" = "true" ]; then
      err="$(jq -r 'if .error then (.error.message // (.error|tostring)) else empty end' <<<"$out")"
      if [ -n "$err" ]; then
        log_yc "OP_ERROR $label op=$id error=$err"
        echo "операция $label (op=$id) завершилась ошибкой: $err" >&2
        if [ "$allow_error" = "1" ]; then
          return 0
        fi
        return 1
      fi
      log_yc "OP_DONE $label op=$id"
      return 0
    fi
    log_yc "OP_WAIT $label op=$id done=$op_done"
    sleep_for="$YC_POLL_INTERVAL"
    now="$(date +%s)"
    if [ $((now + sleep_for)) -gt "$deadline" ]; then
      sleep_for=$((deadline - now))
    fi
    [ "$sleep_for" -gt 0 ] || sleep_for=1
    sleep "$sleep_for"
  done
}

# Ждёт, пока фактический SG node group станет равен want (пустая строка —
# вернуть исходное отсутствие явных SG). Операция YC при изоляции может
# оставаться pending (RECONCILING), поэтому успех определяется по node-group get;
# статус операции только логируется.
ng_wait_sg() {
  local ng="$1" want="$2" label="$3" deadline="$4" op_id="${5:-}"
  local json got status now sleep_for out op_done err
  while :; do
    now="$(date +%s)"
    if [ "$now" -ge "$deadline" ]; then
      log_yc "SG_TIMEOUT $label ng=$ng want=$want"
      echo "$label $ng: SG не стал '$want' до дедлайна" >&2
      return 124
    fi
    json="$(ng_get "$ng")" || return 1
    got="$(ng_sgs "$json")" || return 1
    status="$(ng_status "$json")"
    if [ "$got" = "$want" ]; then
      if [ -n "$op_id" ]; then
        if out="$(yc_call "operation get $label $op_id" operation get "$op_id" --format json)"; then
          op_done="$(jq -r '.done // false' <<<"$out" 2>/dev/null || echo false)"
          err="$(jq -r 'if .error then (.error.message // (.error|tostring)) else empty end' <<<"$out" 2>/dev/null || true)"
          if [ -n "$err" ]; then
            log_yc "OP_ERROR $label op=$op_id done=$op_done error=$err"
          else
            log_yc "OP_STATUS $label op=$op_id done=$op_done"
          fi
        fi
      fi
      log_yc "SG_MATCH $label ng=$ng sg=$got status=$status"
      return 0
    fi
    log_yc "SG_WAIT $label ng=$ng sg=$got want=$want status=$status"
    sleep_for="$YC_POLL_INTERVAL"
    now="$(date +%s)"
    if [ $((now + sleep_for)) -gt "$deadline" ]; then
      sleep_for=$((deadline - now))
    fi
    [ "$sleep_for" -gt 0 ] || sleep_for=1
    sleep "$sleep_for"
  done
}

# Запускает update асинхронно, повторяя при конфликте с ещё идущей операцией
# node group (например, серверный isolate после таймаута CLI). Печатает id.
ng_submit_async_retry() {
  local label="$1" ng="$2" subnets="$3" sgs="$4" deadline="$5"
  local op_id out rc now attempt=1
  while :; do
    now="$(date +%s)"
    if [ "$now" -ge "$deadline" ]; then
      echo "$label $ng: не удалось запустить операцию до дедлайна" >&2
      return 124
    fi
    if out="$(ng_update_async "$label" "$ng" "$subnets" "$sgs" 2>&1)"; then
      rc=0
    else
      rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
      op_id="$out"
      if [ -n "$op_id" ] && [ "$op_id" != "null" ]; then
        break
      fi
      echo "$label $ng: yc не вернул id операции: $out" >&2
    else
      # Пока на node group идёт серверная операция, новый update отклоняется.
      if grep -qiE 'operation.*(conflict|in progress|not finished|already|still)|conflict.*operation|running operation' <<<"$out"; then
        echo "$label $ng: конфликт с идущей операцией, повтор $attempt" >&2
      else
        echo "$out" >&2
        return 1
      fi
    fi
    attempt=$((attempt + 1))
    now="$(date +%s)"
    sleep_for="$YC_POLL_INTERVAL"
    if [ $((now + sleep_for)) -gt "$deadline" ]; then
      sleep_for=$((deadline - now))
    fi
    [ "$sleep_for" -gt 0 ] || sleep_for=1
    sleep "$sleep_for"
  done
  log_yc "SUBMITTED $label ng=$ng op=$op_id"
  printf '%s' "$op_id"
}

state_append() {
  local key="$1" value="$2"
  printf '%s=%s\n' "$key" "$value" >> "$STATE_FILE"
}
