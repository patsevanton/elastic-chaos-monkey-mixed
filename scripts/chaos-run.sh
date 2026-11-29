#!/usr/bin/env bash
# chaos-run.sh — прогон единственного сценария стенда: изоляция зоны ru-central1-a.
# In-cluster chaos (Chaos Mesh) из стенда убран: сбой задаётся на уровне облака
# пустым SG на node group зоны через isolate-zone.sh / restore-zone.sh.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
STEP="${STEP_SECONDS:-120}"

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
echo "zone $zone isolate"
"$ROOT/scripts/isolate-zone.sh" "$zone"
sleep "$STEP"
"$ROOT/scripts/restore-zone.sh"
echo "zone $zone restored"
