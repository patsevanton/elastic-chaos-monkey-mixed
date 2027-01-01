#!/usr/bin/env bash
# verify-load-ids.sh — проверка сохранности подтверждённых bulk-документов
# по ID через логи loadgen и Elasticsearch _mget (#75).
#
# loadgen печатает в stdout `id <id>` для каждого успешного bulk-запроса.
# Скрипт собирает эти ID из логов подов (опционально с --since-time),
# проверяет их наличие в индексе load через _mget батчами по 1000 и
# сравнивает число уникальных ID с _count индекса.
#
# usage: verify-load-ids.sh [--since-time RFC3339] [--ids-file FILE]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SINCE=""
IDS_FILE="$ROOT/.state/loadgen-ids.txt"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --since-time)
      [ "$#" -ge 2 ] || { echo "нужен аргумент у --since-time" >&2; exit 1; }
      SINCE="$2"; shift 2 ;;
    --since-time=*) SINCE="${1#*=}"; shift ;;
    --ids-file)
      [ "$#" -ge 2 ] || { echo "нужен аргумент у --ids-file" >&2; exit 1; }
      IDS_FILE="$2"; shift 2 ;;
    --ids-file=*) IDS_FILE="${1#*=}"; shift ;;
    -h|--help)
      sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "неизвестный аргумент: $1" >&2; exit 1 ;;
  esac
done

mkdir -p "$(dirname "$IDS_FILE")"
if [ ! -s "$IDS_FILE" ]; then
  : > "$IDS_FILE"
  while read -r pod; do
    [ -n "$pod" ] || continue
    if [ -n "$SINCE" ]; then
      kubectl --context app -n load logs "$pod" --since-time="$SINCE" --tail=-1 2>/dev/null || true
    else
      kubectl --context app -n load logs "$pod" --tail=-1 2>/dev/null || true
    fi
  done < <(kubectl --context app -n load get pods -l app=loadgen -o name) \
    | awk '$1 == "id" { print $2 }' >> "$IDS_FILE"
fi

TOTAL="$(wc -l < "$IDS_FILE")"
UNIQ="$(sort -u "$IDS_FILE" | wc -l)"
DUPS=$((TOTAL - UNIQ))
echo "logged_ids=$TOTAL unique=$UNIQ duplicate_lines=$DUPS"

ES_POD="$(kubectl --context elastic -n elastic get pods -o name 2>/dev/null \
  | grep -E 'elastic-es-master-[df]-' | head -n1 | cut -d/ -f2 || true)"
if [ -z "$ES_POD" ]; then
  ES_POD="$(kubectl --context elastic -n elastic get pods -o name 2>/dev/null \
    | grep -E 'elastic-es-master-' | head -n1 | cut -d/ -f2 || true)"
fi
[ -n "$ES_POD" ] || { echo "не нашли под Elasticsearch master" >&2; exit 1; }

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/verify-ids-XXXXXX")"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT
sort -u "$IDS_FILE" | split -l 1000 - "$TMP_DIR/batch_"
FOUND=0
MISSING=0
for batch in "$TMP_DIR"/batch_*; do
  [ -f "$batch" ] || continue
  payload="$(jq -R . < "$batch" | jq -s '{ids: .}')"
  resp="$(printf '%s' "$payload" | kubectl --context elastic -n elastic exec -i "$ES_POD" -- \
    curl -s --max-time 30 -XPOST 'localhost:9200/load/_mget' \
    -H 'Content-Type: application/json' --data-binary @- 2>/dev/null || true)"
  if ! jq -e '.docs' >/dev/null 2>&1 <<<"$resp"; then
    echo "mget: неожиданный ответ: ${resp:0:200}" >&2
    exit 1
  fi
  f="$(jq '[.docs[] | select(.found == true)] | length' <<<"$resp")"
  m="$(jq '[.docs[] | select(.found == false)] | length' <<<"$resp")"
  FOUND=$((FOUND + f))
  MISSING=$((MISSING + m))
done

ES_COUNT="$(kubectl --context elastic -n elastic exec "$ES_POD" -- \
  curl -s --max-time 10 'localhost:9200/load/_count' | jq -r '.count')"

echo "found=$FOUND missing=$MISSING es_count=$ES_COUNT"
printf 'logged_ids\tunique_ids\tduplicate_lines\tfound\tmissing\tes_count\n' > "$ROOT/.state/verify-load-ids.tsv"
printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$TOTAL" "$UNIQ" "$DUPS" "$FOUND" "$MISSING" "$ES_COUNT" \
  >> "$ROOT/.state/verify-load-ids.tsv"
