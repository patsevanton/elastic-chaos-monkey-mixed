#!/usr/bin/env bash
# verify-load-ids.sh — проверка сохранности документов loadgen по ID (#75).
#
# loadgen пишет в stdout журнал попыток:
#   id <id> zone=<zone> node=<node> pod=<pod>        подтверждённый _bulk
#   ambiguous <id> reason=<...> ...                  неоднозначный исход (таймаут/обрыв)
#   err <id> reason=<...> ...                        явная ошибка после всех ретраев
# Скрипт собирает журнал из логов подов (опционально с --since-time),
# проверяет ID категорий через _mget батчами по 1000 и пишет:
#   .state/verify-load-ids.tsv        — сводка подтверждено/найдено/потеряно/дубли
#   .state/verify-load-ids-zones.tsv  — разбивка по зонам клиента из журнала
#
# usage: verify-load-ids.sh [--since-time RFC3339] [--journal-file FILE]
#                           [--ids-file FILE] [--es-pod POD]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SINCE=""
JOURNAL_FILE="$ROOT/.state/loadgen-journal.txt"
IDS_FILE=""
ES_POD=""
MGET_PARALLEL="${MGET_PARALLEL:-8}"
case "$MGET_PARALLEL" in
  ''|*[!0-9]*|0) echo "MGET_PARALLEL должен быть целым числом больше нуля" >&2; exit 1 ;;
esac
while [ "$#" -gt 0 ]; do
  case "$1" in
    --since-time)
      [ "$#" -ge 2 ] || { echo "нужен аргумент у --since-time" >&2; exit 1; }
      SINCE="$2"; shift 2 ;;
    --since-time=*) SINCE="${1#*=}"; shift ;;
    --journal-file)
      [ "$#" -ge 2 ] || { echo "нужен аргумент у --journal-file" >&2; exit 1; }
      JOURNAL_FILE="$2"; shift 2 ;;
    --journal-file=*) JOURNAL_FILE="${1#*=}"; shift ;;
    --ids-file)
      [ "$#" -ge 2 ] || { echo "нужен аргумент у --ids-file" >&2; exit 1; }
      IDS_FILE="$2"; shift 2 ;;
    --ids-file=*) IDS_FILE="${1#*=}"; shift ;;
    --es-pod)
      [ "$#" -ge 2 ] || { echo "нужен аргумент у --es-pod" >&2; exit 1; }
      ES_POD="$2"; shift 2 ;;
    --es-pod=*) ES_POD="${1#*=}"; shift ;;
    -h|--help)
      sed -n '2,14p' "$0"; exit 0 ;;
    *) echo "неизвестный аргумент: $1" >&2; exit 1 ;;
  esac
done

mkdir -p "$(dirname "$JOURNAL_FILE")" "$ROOT/.state"
if [ -n "$IDS_FILE" ] && [ -s "$IDS_FILE" ]; then
  # Совместимость со старым форматом: файл только с подтверждёнными ID.
  awk '{print "id " $1}' "$IDS_FILE" > "$JOURNAL_FILE"
elif [ ! -s "$JOURNAL_FILE" ]; then
  : > "$JOURNAL_FILE"
  while read -r pod; do
    [ -n "$pod" ] || continue
    if [ -n "$SINCE" ]; then
      kubectl --context app -n load logs "$pod" --since-time="$SINCE" --tail=-1 2>/dev/null || true
    else
      kubectl --context app -n load logs "$pod" --tail=-1 2>/dev/null || true
    fi
  done < <(kubectl --context app -n load get pods -l app=loadgen -o name) >> "$JOURNAL_FILE"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/verify-ids-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

# Журнал: категория, id, зона. Дубли строк считаем, уникальные ID — отдельно.
awk '
  $1 == "id" || $1 == "ambiguous" || $1 == "err" {
    cat = $1; id = $2; zone = "-"
    for (i = 3; i <= NF; i++) if ($i ~ /^zone=/) { zone = substr($i, 6); if (zone == "") zone = "-" }
    key = cat SUBSEP id
    if (cat == "id") { id_lines++; id_seen[id] = 1 }
    else if (cat == "ambiguous") { amb_seen[id] = 1; amb_zone[id] = zone }
    else { err_seen[id] = 1; err_zone[id] = zone }
    if (cat == "id") zone_of[id] = zone
  }
  END {
    for (id in id_seen) print id
  }
' "$JOURNAL_FILE" | sort > "$WORK/confirmed.txt"
awk '
  $1 == "ambiguous" { print $2 }
' "$JOURNAL_FILE" | sort -u > "$WORK/ambiguous.txt"
awk '
  $1 == "err" { print $2 }
' "$JOURNAL_FILE" | sort -u > "$WORK/err.txt"
# Подтверждённые дубли строк (одинаковый id подтверждён несколько раз).
awk '$1 == "id" { print $2 }' "$JOURNAL_FILE" > "$WORK/id-lines.txt"
TOTAL_ID_LINES="$(wc -l < "$WORK/id-lines.txt")"
CONFIRMED="$(wc -l < "$WORK/confirmed.txt")"
DUPS=$((TOTAL_ID_LINES - CONFIRMED))
AMBIGUOUS="$(wc -l < "$WORK/ambiguous.txt")"
ERRS="$(wc -l < "$WORK/err.txt")"

if [ -z "$ES_POD" ]; then
  ES_POD="$(kubectl --context elastic -n elastic get pods -o name 2>/dev/null \
    | grep -E 'elastic-es-master-[df]-' | head -n1 | cut -d/ -f2 || true)"
fi
if [ -z "$ES_POD" ]; then
  ES_POD="$(kubectl --context elastic -n elastic get pods -o name 2>/dev/null \
    | grep -E 'elastic-es-master-' | head -n1 | cut -d/ -f2 || true)"
fi
[ -n "$ES_POD" ] || { echo "не нашли под Elasticsearch master" >&2; exit 1; }

# Один батч _mget: печатает "найдено потеряно"; _source=false не тянет
# документы целиком, нужен только флаг found.
mget_batch() {
  local fbuf="$1" payload resp fnum mnum
  payload="$(jq -R . < "$fbuf" | jq -s '{ids: .}')"
  resp="$(printf '%s' "$payload" | kubectl --context elastic -n elastic exec -i "$ES_POD" -- \
    curl -s --max-time 60 -XPOST 'localhost:9200/load/_mget?_source=false' \
    -H 'Content-Type: application/json' --data-binary @- 2>/dev/null || true)"
  if ! jq -e '.docs' >/dev/null 2>&1 <<<"$resp"; then
    echo "mget: неожиданный ответ: ${resp:0:200}" >&2
    return 1
  fi
  fnum="$(jq '[.docs[] | select(.found == true)] | length' <<<"$resp")"
  mnum="$(jq '[.docs[] | select(.found == false)] | length' <<<"$resp")"
  printf '%s %s\n' "$fnum" "$mnum"
}

mget_file() {
  local f="$1" label="$2"
  local found=0 missing=0 fbuf fnum mnum out
  [ -s "$f" ] || { echo "0 0"; return 0; }
  rm -rf "${WORK:?}/$label"
  mkdir -p "$WORK/$label/out"
  split -l 1000 "$f" "$WORK/$label/batch_"
  export -f mget_batch
  export ES_POD WORK label
  # Батчи независимы: проверяем параллельно (MGET_PARALLEL, по умолчанию 8).
  # shellcheck disable=SC2016
  if ! printf '%s\0' "$WORK/$label"/batch_* | xargs -0 -r -n1 -P "$MGET_PARALLEL" \
      bash -c 'mget_batch "$1" > "$WORK/$label/out/$(basename "$1")"' _; then
    echo "mget($label): проверка батчей не удалась" >&2
    exit 1
  fi
  for fbuf in "$WORK/$label"/batch_*; do
    [ -f "$fbuf" ] || continue
    out="$WORK/$label/out/$(basename "$fbuf")"
    if [ ! -s "$out" ]; then
      echo "mget($label): нет результата для $(basename "$fbuf")" >&2
      exit 1
    fi
    read -r fnum mnum < "$out"
    found=$((found + fnum))
    missing=$((missing + mnum))
  done
  echo "$found $missing"
}

read -r CONFIRMED_FOUND CONFIRMED_MISSING < <(mget_file "$WORK/confirmed.txt" confirmed)
read -r AMBIGUOUS_FOUND AMBIGUOUS_MISSING < <(mget_file "$WORK/ambiguous.txt" ambiguous)
read -r ERR_FOUND ERR_MISSING < <(mget_file "$WORK/err.txt" err)

# Сколько неоднозначных ID в итоге всё же подтвердились (повтор с тем же _id).
sort -u "$WORK/ambiguous.txt" > "$WORK/amb.sorted"
sort -u "$WORK/confirmed.txt" > "$WORK/conf.sorted"
AMBIGUOUS_ALSO_CONFIRMED="$(comm -12 "$WORK/amb.sorted" "$WORK/conf.sorted" | wc -l)"

ES_COUNT="$(kubectl --context elastic -n elastic exec "$ES_POD" -- \
  curl -s --max-time 10 'localhost:9200/load/_count' | jq -r '.count')"

# Разбивка по зонам клиента (из журнала; зона определяется loadgen через API ноды).
awk '
  $1 == "id" || $1 == "ambiguous" || $1 == "err" {
    cat = $1; id = $2; zone = "-"
    for (i = 3; i <= NF; i++) if ($i ~ /^zone=/) { zone = substr($i, 6); if (zone == "") zone = "-" }
    key = cat SUBSEP id
    if (!(key in seen)) { seen[key] = 1; n[zone, cat]++ }
  }
  END {
    for (k in n) { split(k, p, SUBSEP); zones[p[1]] = 1 }
    for (z in zones) printf "%s\t%d\t%d\t%d\n", z, n[z, "id"]+0, n[z, "ambiguous"]+0, n[z, "err"]+0
  }
' "$JOURNAL_FILE" | sort > "$WORK/zones.tsv"

printf 'confirmed_unique\tconfirmed_found\tconfirmed_missing\tduplicate_id_lines\tambiguous_unique\tambiguous_found\tambiguous_missing\tambiguous_also_confirmed\terr_unique\terr_found\terr_missing\tes_count\n' \
  > "$ROOT/.state/verify-load-ids.tsv"
printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
  "$CONFIRMED" "$CONFIRMED_FOUND" "$CONFIRMED_MISSING" "$DUPS" \
  "$AMBIGUOUS" "$AMBIGUOUS_FOUND" "$AMBIGUOUS_MISSING" "$AMBIGUOUS_ALSO_CONFIRMED" \
  "$ERRS" "$ERR_FOUND" "$ERR_MISSING" "$ES_COUNT" >> "$ROOT/.state/verify-load-ids.tsv"
printf 'zone\tconfirmed\tambiguous\terr\n' > "$ROOT/.state/verify-load-ids-zones.tsv"
cat "$WORK/zones.tsv" >> "$ROOT/.state/verify-load-ids-zones.tsv"

echo "confirmed=$CONFIRMED found=$CONFIRMED_FOUND missing=$CONFIRMED_MISSING duplicate_lines=$DUPS"
echo "ambiguous=$AMBIGUOUS found=$AMBIGUOUS_FOUND missing=$AMBIGUOUS_MISSING also_confirmed=$AMBIGUOUS_ALSO_CONFIRMED"
echo "err=$ERRS found=$ERR_FOUND missing=$ERR_MISSING es_count=$ES_COUNT"
