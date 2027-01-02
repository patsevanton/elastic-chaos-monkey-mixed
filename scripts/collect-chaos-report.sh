#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

GRAFANA_URL="${GRAFANA_URL:-$(terraform -chdir=terraform output -raw grafana_url)}"
GRAFANA_USER="admin"
GRAFANA_PASSWORD="$(kubectl --context app -n vmks get secret vmks-grafana -o jsonpath='{.data.admin-password}' | base64 -d)"
DS_UID=VictoriaMetrics
STEP_QUERY=15
RATE=1m

ZONES="${ZONES:-ru-central1-a}"
RUN_DATE="${RUN_DATE:-$(date +%F)}"
OUT_DIR="${OUT_DIR:-$ROOT/.state/chaos-report-$RUN_DATE}"
mkdir -p "$OUT_DIR"

NOW="$(date +%s)"
FROM_MS=$(( ${RUN_FROM:-$((NOW - 86400))} * 1000 ))
TO_MS=$(( ${RUN_TO:-$NOW} * 1000 ))

api() { curl -fsS -u "${GRAFANA_USER}:${GRAFANA_PASSWORD}" "$@"; }

# --- сырые аннотации ---
api "$GRAFANA_URL/api/annotations?from=$FROM_MS&to=$TO_MS&limit=2000" > "$OUT_DIR/annotations.json"
jq -r '.[] | [.id, (.time / 1000 | floor), .text, (.tags | join(" "))] | @tsv' \
  "$OUT_DIR/annotations.json" > "$OUT_DIR/annotations.tsv"

# --- классификация событий: SG-изоляция и NLB disable-zones ---
: > "$OUT_DIR/events.tsv"      # epoch kind zone scope action phase
while IFS=$'\t' read -r _id epoch text tags; do
  [ -z "${epoch:-}" ] && continue
  kind=""
  case " $tags " in
    *" sg "*) kind=sg ;;
    *" nlb "*) kind=nlb ;;
    *) continue ;;
  esac
  phase=""
  case " $tags " in
    *" start "*) phase=start ;;
    *" end "*)   phase=end ;;
  esac
  [ -z "$phase" ] && continue
  zone="$(printf '%s\n' "$tags" | tr ' ' '\n' | grep -m1 -E '^(ru-central1-)?[adf]$' || true)"
  case "$zone" in a|d|f) zone="ru-central1-$zone" ;; esac
  [ -z "$zone" ] && continue
  case " $ZONES " in *" $zone "*) ;; *) continue ;; esac
  action=isolate
  case "$text" in *restore*) action=restore ;; esac
  if [ "$kind" = sg ]; then
    scope="$(printf '%s\n' "$tags" | tr ' ' '\n' | grep -m1 -E '^(elastic-master|elastic-data|app)-[adf]$' || true)"
  else
    scope="$(printf '%s\n' "$text" | sed -n 's/.*NLB \([A-Za-z0-9_-]*\).*/\1/p' | head -n1)"
    if [ -z "$scope" ]; then
      scope="$(printf '%s\n' "$tags" | tr ' ' '\n' | grep -m1 -E '^(enp|nlb|lb)[a-z0-9]+$' || true)"
    fi
  fi
  [ -z "$scope" ] && continue
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$epoch" "$kind" "$zone" "$scope" "$action" "$phase" >> "$OUT_DIR/events.tsv"
done < "$OUT_DIR/annotations.tsv"

sort -n -k1,1 "$OUT_DIR/events.tsv" > "$OUT_DIR/events.sorted"

# --- окна событий: i-й start -> i-й end по (kind,zone,scope,action) ---
awk -F'\t' '
  $6 == "start" { k = $2 SUBSEP $3 SUBSEP $4 SUBSEP $5; sc[k]++; st[k, sc[k]] = $1 }
  $6 == "end"   { k = $2 SUBSEP $3 SUBSEP $4 SUBSEP $5; ec[k]++; en[k, ec[k]] = $1 }
  END {
    for (k in sc) {
      n = sc[k]; if (ec[k] < n) n = ec[k]
      split(k, b, SUBSEP)
      for (i = 1; i <= n; i++) printf "%s\t%s\t%s\t%s\t%s\t%s\n", b[1], b[2], b[3], b[4], st[k, i], en[k, i]
    }
  }
' "$OUT_DIR/events.sorted" > "$OUT_DIR/events_windows.tsv.annotations"

# --- фактические интервалы изоляции из .state/chaos-events.tsv (#78) ---
# Приоритет у фактических времён start/end, которые пишут isolate-zone.sh и
# restore-zone.sh: isolate-аннотация остаётся открытой до restore, поэтому
# окно event покрывает всё время воздействия, а не только применение SG/NLB.
ACTUAL_EVENTS="${CHAOS_EVENTS_FILE:-$ROOT/.state/chaos-events.tsv}"
: > "$OUT_DIR/events_windows.tsv.actual"
if [ -f "$ACTUAL_EVENTS" ]; then
  awk -F'\t' -v from="${RUN_FROM:-0}" -v to="${RUN_TO:-$NOW}" '
    $5 == "start" { k = $2 SUBSEP $3 SUBSEP $4; sc[k]++; st[k, sc[k]] = $1 }
    $5 == "end"   { k = $2 SUBSEP $3 SUBSEP $4; ec[k]++; en[k, ec[k]] = $1 }
    END {
      for (k in sc) {
        n = sc[k]; if (ec[k] < n) n = ec[k]
        split(k, b, SUBSEP)
        for (i = 1; i <= n; i++) {
          s = st[k, i]; e = en[k, i]
          if (s >= from && s <= to)
            printf "%s\t%s\t%s\tisolate\t%s\t%s\n", b[1], b[2], b[3], s, e
        }
      }
    }
  ' "$ACTUAL_EVENTS" | sort -n -k5,5 > "$OUT_DIR/events_windows.tsv.actual"
fi

if [ -s "$OUT_DIR/events_windows.tsv.actual" ]; then
  # Фактические isolate-окна заменяют пару start/end из аннотаций для тех же
  # (kind, zone, scope); restore-окна и старые аннотации без факта остаются.
  awk -F'\t' '
    FNR == NR { key = $1 SUBSEP $2 SUBSEP $3; actual[key] = 1; print; next }
    {
      key = $1 SUBSEP $2 SUBSEP $3
      if ($4 == "isolate" && (key in actual)) next
      print
    }
  ' "$OUT_DIR/events_windows.tsv.actual" "$OUT_DIR/events_windows.tsv.annotations" \
    > "$OUT_DIR/events_windows.tsv"
else
  cp "$OUT_DIR/events_windows.tsv.annotations" "$OUT_DIR/events_windows.tsv"
fi

# --- метрики эффекта (все агрегированы в одну серию) ---
METRICS="$(cat <<EOF
bulk_err_pct|100 * sum(rate(loadgen_bulk_err_total[${RATE}])) / clamp_min(sum(rate(loadgen_bulk_ok_total[${RATE}])) + sum(rate(loadgen_bulk_err_total[${RATE}])), 1)
search_err_pct|100 * sum(rate(loadgen_search_err_total[${RATE}])) / clamp_min(sum(rate(loadgen_search_ok_total[${RATE}])) + sum(rate(loadgen_search_err_total[${RATE}])), 1)
bulk_ok_rps|sum(rate(loadgen_bulk_ok_total[${RATE}]))
bulk_ok_total|sum(loadgen_bulk_ok_total)
search_ok_rps|sum(rate(loadgen_search_ok_total[${RATE}]))
bulk_p50_s|histogram_quantile(0.50, sum(rate(loadgen_bulk_duration_seconds_bucket[${RATE}])) by (le))
bulk_p99_s|histogram_quantile(0.99, sum(rate(loadgen_bulk_duration_seconds_bucket[${RATE}])) by (le))
search_p50_s|histogram_quantile(0.50, sum(rate(loadgen_search_duration_seconds_bucket[${RATE}])) by (le))
search_p99_s|histogram_quantile(0.99, sum(rate(loadgen_search_duration_seconds_bucket[${RATE}])) by (le))
bulk_err_timeout_rps|sum(rate(loadgen_bulk_errors_total{reason="timeout"}[${RATE}]))
bulk_err_http5xx_rps|sum(rate(loadgen_bulk_errors_total{reason="http_5xx"}[${RATE}]))
bulk_err_http429_rps|sum(rate(loadgen_bulk_errors_total{reason="http_429"}[${RATE}]))
bulk_err_network_rps|sum(rate(loadgen_bulk_errors_total{reason="network"}[${RATE}]))
bulk_err_other_rps|sum(rate(loadgen_bulk_errors_total{reason="other"}[${RATE}]))
bulk_retries_rps|sum(rate(loadgen_bulk_retries_total[${RATE}]))
bulk_ambiguous_rps|sum(rate(loadgen_bulk_ambiguous_total[${RATE}]))
search_err_timeout_rps|sum(rate(loadgen_search_errors_total{reason="timeout"}[${RATE}]))
search_err_http5xx_rps|sum(rate(loadgen_search_errors_total{reason="http_5xx"}[${RATE}]))
search_err_http429_rps|sum(rate(loadgen_search_errors_total{reason="http_429"}[${RATE}]))
search_err_shard_failed_rps|sum(rate(loadgen_search_errors_total{reason="shard_failed"}[${RATE}]))
search_err_timed_out_rps|sum(rate(loadgen_search_errors_total{reason="timed_out"}[${RATE}]))
search_err_other_rps|sum(rate(loadgen_search_errors_total{reason="other"}[${RATE}]))
search_retries_rps|sum(rate(loadgen_search_retries_total[${RATE}]))
search_shards_failed_rps|sum(rate(loadgen_search_shards_failed_total[${RATE}]))
search_timed_out_rps|sum(rate(loadgen_search_timed_out_total[${RATE}]))
es_health_yellow|max(elasticsearch_cluster_health_status{cluster_name="elastic",color="yellow"})
es_health_red|max(elasticsearch_cluster_health_status{cluster_name="elastic",color="red"})
es_nodes|sum(elasticsearch_cluster_health_number_of_nodes{cluster_name="elastic"})
es_unassigned|sum(elasticsearch_cluster_health_unassigned_shards{cluster_name="elastic"})
es_initializing|sum(elasticsearch_cluster_health_initializing_shards{cluster_name="elastic"})
es_relocating|sum(elasticsearch_cluster_health_relocating_shards{cluster_name="elastic"})
es_docs_load|sum(max by (name) (elasticsearch_indices_docs_primary{cluster_name="elastic",index="load"}))
es_rejected_rps|sum(rate(elasticsearch_thread_pool_rejected_count{cluster_name="elastic"}[${RATE}]))
es_queue|sum(elasticsearch_thread_pool_queue_count{cluster_name="elastic"})
es_pending|sum(elasticsearch_cluster_health_number_of_pending_tasks{cluster_name="elastic"})
es_search_ms|1000 * sum(rate(elasticsearch_indices_search_query_time_seconds{cluster_name="elastic"}[${RATE}])) / clamp_min(sum(rate(elasticsearch_indices_search_query_total{cluster_name="elastic"}[${RATE}])), 1)
es_index_ms|1000 * sum(rate(elasticsearch_indices_indexing_index_time_seconds_total{cluster_name="elastic"}[${RATE}])) / clamp_min(sum(rate(elasticsearch_indices_indexing_index_total{cluster_name="elastic"}[${RATE}])), 1)
goldpinger_health|max(goldpinger_cluster_health_total)
goldpinger_unhealthy|sum(goldpinger_nodes_health_total{status="unhealthy"})
goldpinger_p99_s|histogram_quantile(0.99, sum(rate(goldpinger_peers_response_time_s_bucket[${RATE}])) by (le))
cilium_avg_s|avg(cilium_node_connectivity_latency_seconds)
cilium_max_s|max(cilium_node_connectivity_latency_seconds)
EOF
)"

iso() { date -u -d "@$1" +%FT%TZ; }

# refmap: M1<TAB>bulk_err_pct ...
awk -F'|' 'NF==2 && $1!="" {printf "M%d\t%s\n", ++i, $1}' <<<"$METRICS" > "$OUT_DIR/refmap.tsv"

QUERIES_JSON="$(
  i=0
  printf '['
  while IFS=$'\t' read -r ref mname; do
    [ -z "${ref:-}" ] && continue
    expr="$(awk -F'|' -v n="$mname" '$1==n{print $2}' <<<"$METRICS")"
    i=$((i + 1))
    [ "$i" -gt 1 ] && printf ','
    jq -cn --arg ref "$ref" --arg expr "$expr" --arg uid "$DS_UID" --argjson iv "${STEP_QUERY}000" \
      '{refId:$ref,datasource:{type:"prometheus",uid:$uid},expr:$expr,range:true,intervalMs:$iv,maxDataPoints:2000}'
  done < "$OUT_DIR/refmap.tsv"
  printf ']'
)"

# один batched-запрос на окно; печатает "name ts value"
batch_query() {
  local start="$1" end="$2"
  api -H 'Content-Type: application/json' -X POST "$GRAFANA_URL/api/ds/query" -d "$(
    jq -cn --argjson q "$QUERIES_JSON" --arg from "$(( start * 1000 ))" --arg to "$(( end * 1000 ))" \
      '{queries:$q, from:$from, to:$to}'
  )" | jq -r --slurpfile map <(jq -Rn '[inputs|split("\t")]' <"$OUT_DIR/refmap.tsv") '
    ($map[0] | map({key: .[0], value: .[1]}) | from_entries) as $names
    | .results | to_entries[]
    | .key as $ref | ($names[$ref]) as $name
    | .value.frames[0].data.values[0] as $ts
    | .value.frames[0].data.values[1] as $vs
    | select($ts != null)
    | range(0; ($ts | length))
    | "\($name)\t\(($ts[.] / 1000) | floor)\t\($vs[.])"
  ' 2>/dev/null
}

printf 'idx\tkind\tzone\tscope\taction\tstart\tend\tpre_start\tpre_end\n' > "$OUT_DIR/windows.tsv"

EVENT_N=0
run_event() {
  local kind="$1" zone="$2" scope="$3" action="$4" start="$5" end="$6" text="$7"
  EVENT_N=$((EVENT_N + 1))
  local dur=$(( end - start )); [ "$dur" -lt 60 ] && dur=60
  local pre_start=$(( start - dur )) pre_end=$start
  local name
  name="$(printf '%02d-%s-%s-%s-%s' "$EVENT_N" "$kind" "$zone" "$scope" "${action:-x}" | tr '/ ' '__')"
  local out="$OUT_DIR/$name.tsv"
  printf 'phase\tmetric\tts\tvalue\n' > "$out"
  local resp
  resp="$(batch_query "$pre_start" "$pre_end")" || resp=""
  while IFS=$'\t' read -r m ts val; do
    [ -z "${ts:-}" ] && continue
    printf 'pre\t%s\t%s\t%s\n' "$m" "$ts" "$val" >> "$out"
  done <<<"$resp"
  resp="$(batch_query "$start" "$end")" || resp=""
  while IFS=$'\t' read -r m ts val; do
    [ -z "${ts:-}" ] && continue
    printf 'event\t%s\t%s\t%s\n' "$m" "$ts" "$val" >> "$out"
  done <<<"$resp"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$EVENT_N" "$kind" "$zone" "$scope" "${action:--}" "$(iso "$start")" "$(iso "$end")" "$(iso "$pre_start")" "$(iso "$pre_end")" \
    >> "$OUT_DIR/windows.tsv"
  printf '%s\t%s\n' "$name" "$text" >> "$OUT_DIR/events.txt"
  echo "собрано: $name [$kind $zone $scope${action:+ $action}] $(iso "$start") .. $(iso "$end")"
}

while IFS=$'\t' read -r kind zone scope action start end; do
  [ -z "${zone:-}" ] && continue
  run_event "$kind" "$zone" "$scope" "$action" "$start" "$end" "$kind $zone: $action $scope"
done < "$OUT_DIR/events_windows.tsv"

# --- анализ: pre-окно vs event-окно по каждой метрике ---
ANALYSIS="$OUT_DIR/analysis.tsv"
printf 'idx\tkind\tzone\tscope\taction\tmetric\tpre_min\tpre_avg\tpre_max\tev_min\tev_avg\tev_max\tdelta_pct\n' > "$ANALYSIS"

analyze_file() {
  local idx="$1" kind="$2" zone="$3" scope="$4" action="$5" f="$6"
  awk -F'\t' -v idx="$idx" -v kind="$kind" -v zone="$zone" -v scope="$scope" -v action="$action" '
    NR == 1 { next }
    $4 == "" { next }
    {
      m = $2; ph = $1; v = $4 + 0
      if (ph == "pre") { if (!(m in pn)) { pmin[m] = v; pmax[m] = v }; if (v < pmin[m]) pmin[m] = v; if (v > pmax[m]) pmax[m] = v; psum[m] += v; pn[m]++ }
      else { if (!(m in en)) { emin[m] = v; emax[m] = v }; if (v < emin[m]) emin[m] = v; if (v > emax[m]) emax[m] = v; esum[m] += v; en[m]++ }
      if (!(m in seen)) { seen[m] = 1; order[++k] = m }
    }
    END {
      for (i = 1; i <= k; i++) {
        m = order[i]
        pminv = (m in pn) ? sprintf("%.4f", pmin[m]) : ""
        pavg = (m in pn) ? sprintf("%.4f", psum[m] / pn[m]) : ""
        pmaxv = (m in pn) ? sprintf("%.4f", pmax[m]) : ""
        eminv = (m in en) ? sprintf("%.4f", emin[m]) : ""
        eavg = (m in en) ? sprintf("%.4f", esum[m] / en[m]) : ""
        emaxv = (m in en) ? sprintf("%.4f", emax[m]) : ""
        d = ""
        if (pmaxv != "" && emaxv != "") d = (pmaxv + 0 == 0) ? ((emaxv + 0 == 0) ? "0" : "inf") : sprintf("%.1f", 100 * (emaxv - pmaxv) / pmaxv)
        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", idx, kind, zone, scope, action, m, pminv, pavg, pmaxv, eminv, eavg, emaxv, d
      }
    }
  ' "$f"
}

while IFS=$'\t' read -r idx kind zone scope action start end pre_start pre_end; do
  [ "$idx" = "idx" ] && continue
  [ "$action" = "-" ] && action=""
  f="$OUT_DIR/$(printf '%02d-%s-%s-%s-%s' "$idx" "$kind" "$zone" "$scope" "${action:-x}" | tr '/ ' '__').tsv"
  [ -f "$f" ] || continue
  analyze_file "$idx" "$kind" "$zone" "$scope" "$action" "$f" >> "$ANALYSIS"
done < "$OUT_DIR/windows.tsv"

# --- сверка подтверждённых bulk с числом первичных документов индекса load (#75) ---
# Считаем прирост loadgen_bulk_ok_total и es_docs_load на общем интервале
# событий (от первого pre-окна до конца последнего event-окна). Расхождение
# возможно из-за задержки скрейпа на границах и не означает потерю данных
# само по себе — см. оговорку в отчёте.
REC_FROM="" REC_TO=""
while IFS=$'\t' read -r _idx _kind _zone _scope _action _start _end _pre_start _pre_end; do
  [ "$_idx" = "idx" ] && continue
  [ -z "${_pre_start:-}" ] && continue
  s="$(date -u -d "$_pre_start" +%s)"
  e="$(date -u -d "$_end" +%s)"
  [ -z "$REC_FROM" ] || [ "$s" -lt "$REC_FROM" ] && REC_FROM="$s"
  [ -z "$REC_TO" ] || [ "$e" -gt "$REC_TO" ] && REC_TO="$e"
done < "$OUT_DIR/windows.tsv"
printf 'metric\tfirst_ts\tfirst\tlast_ts\tlast\tdelta\n' > "$OUT_DIR/conservation.tsv"
if [ -n "$REC_FROM" ] && [ -n "$REC_TO" ] && [ "$REC_TO" -gt "$REC_FROM" ]; then
  resp="$(batch_query "$REC_FROM" "$REC_TO")" || resp=""
  printf '%s\n' "$resp" | awk -F'\t' '
    $1 == "bulk_ok_total" || $1 == "es_docs_load" {
      m = $1; ts = $2 + 0; v = $3 + 0
      if (!(m in seen) || ts < first_ts[m]) { first_ts[m] = ts; first[m] = v }
      if (!(m in seen) || ts > last_ts[m]) { last_ts[m] = ts; last[m] = v }
      seen[m] = 1
    }
    END {
      split("bulk_ok_total es_docs_load", order, " ")
      for (i = 1; i <= 2; i++) {
        m = order[i]
        if (m in seen)
          printf "%s\t%d\t%.0f\t%d\t%.0f\t%.0f\n", m, first_ts[m], first[m], last_ts[m], last[m], last[m] - first[m]
      }
    }
  ' >> "$OUT_DIR/conservation.tsv"
fi

echo "сырые данные: $OUT_DIR"
echo "окна: $OUT_DIR/windows.tsv"
echo "анализ: $ANALYSIS"
echo "сверка: $OUT_DIR/conservation.tsv"

# --- markdown-отчёт с таблицами и ссылками на графики (детерминированно) ---
RUN_DATE="$RUN_DATE" OUT_DIR="$OUT_DIR" ZONES="$ZONES" "$ROOT/scripts/make-chaos-report.sh"
