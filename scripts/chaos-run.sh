#!/usr/bin/env bash
# chaos-run.sh — прогон сценария изоляции зоны ru-central1-a.
# Метод задаётся --method sg (по умолчанию, пустой SG на node group) или
# --method nlb-disable (disable-zones на всех NLB стенда); сам сбой выполняет
# isolate-zone.sh, откат — restore-zone.sh (в том числе из trap на EXIT).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
STEP="${STEP_SECONDS:-120}"
METHOD="${METHOD:-sg}"
NLB_HOLD="${NLB_HOLD:-180}"
SCOPE_NG="${SCOPE_NG:-}"
SCOPE_NLB_ID="${SCOPE_NLB_ID:-}"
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
    --ng)
      [ "$#" -ge 2 ] || { echo "нужен аргумент у --ng" >&2; exit 1; }
      SCOPE_NG="$2"; shift 2 ;;
    --ng=*)
      SCOPE_NG="${1#*=}"; shift ;;
    --nlb-id)
      [ "$#" -ge 2 ] || { echo "нужен аргумент у --nlb-id" >&2; exit 1; }
      SCOPE_NLB_ID="$2"; shift 2 ;;
    --nlb-id=*)
      SCOPE_NLB_ID="${1#*=}"; shift ;;
    *)
      echo "неизвестный аргумент: $1" >&2; exit 1 ;;
  esac
done

cleanup() {
  if [ -f "$ROOT/.state/zone-isolate.env" ]; then
    # restore-zone.sh сам удаляет state при успехе. При сбое state сохраняем,
    # чтобы зону можно было починить вручную (rm -f здесь терял бы откат).
    "$ROOT/scripts/restore-zone.sh" || {
      echo "restore-zone.sh не удался — state $ROOT/.state/zone-isolate.env сохранён для ручного восстановления" >&2
    }
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# Перед началом работ: если остался state от прошлого прогона — восстановить зону.
# State удаляет только успешный restore-zone.sh (и это единственный удаляющий его
# путь); при сбое restore прогон прерываем, чтобы state остался для ручного отката.
preflight_state() {
  local sf="$ROOT/.state/zone-isolate.env"
  [ -f "$sf" ] || return 0
  echo "найден $sf от прошлого прогона"
  if "$ROOT/scripts/restore-zone.sh"; then
    echo "зона восстановлена, state очищен"
  else
    echo "restore не удался — state $sf сохранён, прогон прерван" >&2
    exit 1
  fi
}
preflight_state

zone=ru-central1-a
echo "zone $zone isolate method=$METHOD"
ISOLATE_ARGS=("$zone" --method "$METHOD" --nlb-hold "$NLB_HOLD")
[ -n "$SCOPE_NG" ] && ISOLATE_ARGS+=(--ng "$SCOPE_NG")
[ -n "$SCOPE_NLB_ID" ] && ISOLATE_ARGS+=(--nlb-id "$SCOPE_NLB_ID")
"$ROOT/scripts/isolate-zone.sh" "${ISOLATE_ARGS[@]}"
sleep "$STEP"
"$ROOT/scripts/restore-zone.sh"
echo "zone $zone restored"
