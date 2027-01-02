#!/usr/bin/env bash
# make-chaos-report.sh — детерминированная генерация отчёта docs/chaos-report-<date>.md
# из уже собранных скриптом collect-chaos-report.sh данных (.state/chaos-report-<date>/).
#
# Таблицы и ссылки на графики строит скрипт; качественные «Вывод»/«Ключевые находки»
# дописывает AI (см. AGENTS.md). Для каждого события берётся единый набор метрик
# (effect_metrics), поэтому колонки «Дашборд → панель» и «График» покрывают любую
# метрику, которую AI может упомянуть в «Выводе». AI обязан называть в тексте
# только метрики из набора события — иначе появится упоминание без ссылки.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

RUN_DATE="${RUN_DATE:-$(date +%F)}"
OUT_DIR="${OUT_DIR:-$ROOT/.state/chaos-report-$RUN_DATE}"
REPORT="$ROOT/docs/chaos-report-$RUN_DATE.md"
ZONES="${ZONES:-ru-central1-a}"
GRAFANA_URL="${GRAFANA_URL:-$(terraform -chdir=terraform output -raw grafana_url 2>/dev/null || echo '')}"
DS_UID=VictoriaMetrics
RATE=1m

[ -f "$OUT_DIR/windows.tsv" ] || { echo "нет $OUT_DIR/windows.tsv — сначала collect-chaos-report.sh" >&2; exit 1; }

# --- выражения метрик (источник истины для ссылок) ---
expr_of() {
  case "$1" in
    bulk_err_pct)          echo "100 * sum(rate(loadgen_bulk_err_total[${RATE}])) / clamp_min(sum(rate(loadgen_bulk_ok_total[${RATE}])) + sum(rate(loadgen_bulk_err_total[${RATE}])), 1)" ;;
    search_err_pct)        echo "100 * sum(rate(loadgen_search_err_total[${RATE}])) / clamp_min(sum(rate(loadgen_search_ok_total[${RATE}])) + sum(rate(loadgen_search_err_total[${RATE}])), 1)" ;;
    bulk_ok_rps)           echo "sum(rate(loadgen_bulk_ok_total[${RATE}]))" ;;
    search_ok_rps)         echo "sum(rate(loadgen_search_ok_total[${RATE}]))" ;;
    bulk_p99_s)            echo "histogram_quantile(0.99, sum(rate(loadgen_bulk_duration_seconds_bucket[${RATE}])) by (le))" ;;
    search_p99_s)          echo "histogram_quantile(0.99, sum(rate(loadgen_search_duration_seconds_bucket[${RATE}])) by (le))" ;;
    bulk_err_timeout_rps)  echo "sum(rate(loadgen_bulk_errors_total{reason=\"timeout\"}[${RATE}]))" ;;
    bulk_err_http5xx_rps)  echo "sum(rate(loadgen_bulk_errors_total{reason=\"http_5xx\"}[${RATE}]))" ;;
    bulk_err_http429_rps)  echo "sum(rate(loadgen_bulk_errors_total{reason=\"http_429\"}[${RATE}]))" ;;
    bulk_err_network_rps)  echo "sum(rate(loadgen_bulk_errors_total{reason=\"network\"}[${RATE}]))" ;;
    bulk_err_other_rps)    echo "sum(rate(loadgen_bulk_errors_total{reason=\"other\"}[${RATE}]))" ;;
    bulk_retries_rps)      echo "sum(rate(loadgen_bulk_retries_total[${RATE}]))" ;;
    bulk_ambiguous_rps)    echo "sum(rate(loadgen_bulk_ambiguous_total[${RATE}]))" ;;
    search_err_timeout_rps) echo "sum(rate(loadgen_search_errors_total{reason=\"timeout\"}[${RATE}]))" ;;
    search_err_http5xx_rps) echo "sum(rate(loadgen_search_errors_total{reason=\"http_5xx\"}[${RATE}]))" ;;
    search_err_http429_rps) echo "sum(rate(loadgen_search_errors_total{reason=\"http_429\"}[${RATE}]))" ;;
    search_err_shard_failed_rps) echo "sum(rate(loadgen_search_errors_total{reason=\"shard_failed\"}[${RATE}]))" ;;
    search_err_timed_out_rps) echo "sum(rate(loadgen_search_errors_total{reason=\"timed_out\"}[${RATE}]))" ;;
    search_err_other_rps) echo "sum(rate(loadgen_search_errors_total{reason=\"other\"}[${RATE}]))" ;;
    search_retries_rps)    echo "sum(rate(loadgen_search_retries_total[${RATE}]))" ;;
    search_shards_failed_rps) echo "sum(rate(loadgen_search_shards_failed_total[${RATE}]))" ;;
    search_timed_out_rps)  echo "sum(rate(loadgen_search_timed_out_total[${RATE}]))" ;;
    es_unassigned)         echo 'sum(elasticsearch_cluster_health_unassigned_shards{cluster_name="elastic"})' ;;
    es_initializing)       echo 'sum(elasticsearch_cluster_health_initializing_shards{cluster_name="elastic"})' ;;
    es_relocating)         echo 'sum(elasticsearch_cluster_health_relocating_shards{cluster_name="elastic"})' ;;
    es_health_red)         echo 'max(elasticsearch_cluster_health_status{cluster_name="elastic",color="red"})' ;;
    es_nodes)              echo 'sum(elasticsearch_cluster_health_number_of_nodes{cluster_name="elastic"})' ;;
    es_queue)              echo 'sum(elasticsearch_thread_pool_queue_count{cluster_name="elastic"})' ;;
    es_pending)           echo 'sum(elasticsearch_cluster_health_number_of_pending_tasks{cluster_name="elastic"})' ;;
    es_rejected_rps)       echo "sum(rate(elasticsearch_thread_pool_rejected_count{cluster_name=\"elastic\"}[${RATE}]))" ;;
    es_docs_load)         echo 'sum(max by (name) (elasticsearch_indices_docs_primary{cluster_name="elastic",index="load"}))' ;;
    es_index_ms)         echo "1000 * sum(rate(elasticsearch_indices_indexing_index_time_seconds_total{cluster_name=\"elastic\"}[${RATE}])) / clamp_min(sum(rate(elasticsearch_indices_indexing_index_total{cluster_name=\"elastic\"}[${RATE}])), 1)" ;;
    es_search_ms)         echo "1000 * sum(rate(elasticsearch_indices_search_query_time_seconds{cluster_name=\"elastic\"}[${RATE}])) / clamp_min(sum(rate(elasticsearch_indices_search_query_total{cluster_name=\"elastic\"}[${RATE}])), 1)" ;;
    goldpinger_unhealthy) echo 'sum(goldpinger_nodes_health_total{status="unhealthy"})' ;;
    cilium_max_s)          echo 'max(cilium_node_connectivity_latency_seconds)' ;;
    *) return 1 ;;
  esac
}

# --- дашборд/панель, где видна метрика (для колонки «Дашборд → панель») ---
# Формат: "uid дашборда|Название дашборда|Название панели"
dashboard_panel() {
  case "$1" in
    bulk_err_pct)         echo "elastic-loadgen-app|elastic-loadgen-app|Bulk error rate" ;;
    search_err_pct)       echo "elastic-loadgen-app|elastic-loadgen-app|Search error rate" ;;
    bulk_ok_rps)          echo "elastic-loadgen-app|elastic-loadgen-app|Bulk throughput" ;;
    search_ok_rps)        echo "elastic-loadgen-app|elastic-loadgen-app|Search rate" ;;
    bulk_p99_s)           echo "elastic-loadgen-app|elastic-loadgen-app|Bulk latency (p50/p90/p99)" ;;
    search_p99_s)         echo "elastic-loadgen-app|elastic-loadgen-app|Search latency (p50/p90/p99)" ;;
    bulk_err_timeout_rps|bulk_err_http5xx_rps|bulk_err_http429_rps|bulk_err_network_rps|bulk_err_other_rps)
      echo "elastic-loadgen-app|elastic-loadgen-app|Bulk errors by reason" ;;
    bulk_retries_rps|bulk_ambiguous_rps)
      echo "elastic-loadgen-app|elastic-loadgen-app|Bulk retries and ambiguous" ;;
    search_err_timeout_rps|search_err_http5xx_rps|search_err_http429_rps|search_err_shard_failed_rps|search_err_timed_out_rps|search_err_other_rps)
      echo "elastic-loadgen-app|elastic-loadgen-app|Search errors by query and reason" ;;
    search_retries_rps|search_shards_failed_rps|search_timed_out_rps)
      echo "elastic-loadgen-app|elastic-loadgen-app|Search retries, shard failures, timeouts" ;;
    es_unassigned)        echo "elasticsearch-cluster|elasticsearch-cluster|unassigned shards" ;;
    es_initializing)      echo "elasticsearch-cluster|elasticsearch-cluster|unassigned / initializing / relocating shards" ;;
    es_relocating)        echo "elasticsearch-cluster|elasticsearch-cluster|unassigned / initializing / relocating shards" ;;
    es_health_red)        echo "elasticsearch-cluster|elasticsearch-cluster|cluster health: red / yellow" ;;
    es_nodes)             echo "elasticsearch-cluster|elasticsearch-cluster|number of nodes" ;;
    es_queue)             echo "elasticsearch-cluster|elasticsearch-cluster|thread pool: в очереди (по пулам indexing/search)" ;;
    es_pending)           echo "elasticsearch-cluster|elasticsearch-cluster|pending tasks (master queue)" ;;
    es_rejected_rps)      echo "elasticsearch-cluster|elasticsearch-cluster|thread pool: rejections (ops/s)" ;;
    es_docs_load)         echo "elasticsearch-cluster|elasticsearch-cluster|documents (всего первичных)" ;;
    es_index_ms)          echo "elasticsearch-cluster|elasticsearch-cluster|indexing время (ms/операцию)" ;;
    es_search_ms)         echo "elasticsearch-cluster|elasticsearch-cluster|search: query + fetch время (ms/операцию)" ;;
    goldpinger_unhealthy) echo "goldpinger|goldpinger|healthy / unhealthy узлов" ;;
    cilium_max_s)         echo "cilium-node-latency|Cilium Node Connectivity Latency|Top 10 per-nodes Cilium ICMP Latency" ;;
    *) return 1 ;;
  esac
}

# --- какие метрики показывать для события (и в тексте, и на графике) ---
# Единый набор на любое событие изоляции (SG или NLB): любая метрика, которую AI может
# упомянуть в «Выводе», обязана присутствовать здесь — тогда ссылки на дашборд
# и график гарантированно покрывают текст.
effect_metrics() {
  echo "bulk_err_pct search_err_pct bulk_ok_rps search_ok_rps bulk_p99_s search_p99_s \
bulk_err_timeout_rps bulk_err_http5xx_rps bulk_err_http429_rps bulk_err_network_rps bulk_err_other_rps \
bulk_retries_rps bulk_ambiguous_rps \
search_err_timeout_rps search_err_http5xx_rps search_err_http429_rps search_err_shard_failed_rps \
search_err_timed_out_rps search_err_other_rps search_retries_rps search_shards_failed_rps search_timed_out_rps \
es_unassigned es_initializing es_relocating es_health_red es_nodes es_queue es_pending \
es_rejected_rps es_docs_load es_index_ms es_search_ms goldpinger_unhealthy cilium_max_s"
}

epoch() { date -u -d "$1" +%s; }

# --- сборка Explore-URL через jq (@uri) ---
explore_url() {
  local frm_ms="$1" to_ms="$2"; shift 2
  local qjson="[]" m
  for m in "$@"; do
    qjson="$(jq -c --argjson q "$qjson" --arg e "$(expr_of "$m")" --arg uid "$DS_UID" \
      '$q + [{refId:(($q|length)|[65+.]|implode),expr:$e,datasource:{type:"prometheus",uid:$uid},editorMode:"code",range:true,instant:false}]' <<<null)"
  done
  local pane
  pane="$(jq -cn --argjson q "$qjson" --arg uid "$DS_UID" --arg from "$frm_ms" --arg to "$to_ms" \
    '{a1:{datasource:$uid,queries:$q,range:{from:$from,to:$to}}}')"
  printf '%s/explore?schemaVersion=1&orgId=1&panes=%s' "$GRAFANA_URL" "$(jq -rn --arg p "$pane" '$p|@uri')"
}

link_for() {
  local idx="$1" pre_start="$2" end="$3"; shift 3
  local url; url="$(explore_url "$(( $(epoch "$pre_start") * 1000 ))" "$(( $(epoch "$end") * 1000 ))" "$@")"
  printf '[график](%s)' "$url"
}

# --- ссылка на дашборд за окно pre+event ---
dash_url() {
  local uid="$1" pre_start="$2" end="$3"
  printf '%s/d/%s?from=%s&to=%s' "$GRAFANA_URL" "$uid" "$(( $(epoch "$pre_start") * 1000 ))" "$(( $(epoch "$end") * 1000 ))"
}

# --- ячейка «Дашборд → панель» по списку метрик (панели группируются по дашборду) ---
where_cell() {
  local pre_start="$1" end="$2"; shift 2
  local m map uid dname pname out="" nopanel=""
  local -A dname_of panels_of
  local -a order
  for m in "$@"; do
    if map="$(dashboard_panel "$m" 2>/dev/null)"; then
      uid="$(cut -d'|' -f1 <<<"$map")"
      dname="$(cut -d'|' -f2 <<<"$map")"
      pname="$(cut -d'|' -f3 <<<"$map")"
      if [ -z "${dname_of[$uid]:-}" ]; then order+=("$uid"); dname_of[$uid]="$dname"; fi
      panels_of[$uid]+="«${pname}», "
    else
      nopanel+="\`$m\`, "
    fi
  done
  for uid in "${order[@]}"; do
    out+="[${dname_of[$uid]}]($(dash_url "$uid" "$pre_start" "$end")) → ${panels_of[$uid]%, } ; "
  done
  [ -n "$nopanel" ] && out+="${nopanel%, } — нет панели; "
  printf '%s' "${out%; }"
}

label_for() {
  local kind="$1" action="$2" scope="$3"
  if [ "$kind" = nlb ]; then
    printf "\`%s NLB %s\`" "${action:-isolate}" "$scope"
  else
    printf "\`%s SG %s\`" "${action:-isolate}" "$scope"
  fi
}

{
  echo "# Отчёт о влиянии аннотаций: зона \`$ZONES\`"
  echo
  echo "**Дата прогона:** $RUN_DATE"
  echo "**Зона:** \`$ZONES\` (изоляция зоны выполняется только для неё)"
  echo "**Источник данных:** аннотации Grafana + метрики VictoriaMetrics"
  echo "**Сбор:** \`RUN_FROM=<epoch> ZONES=$ZONES scripts/collect-chaos-report.sh\`"
  echo "**Сырые данные:** \`.state/chaos-report-$RUN_DATE/\` (\`windows.tsv\`, \`analysis.tsv\`, \`*.tsv\`)"
  echo
  echo "## Методика"
  echo
  echo "Скрипт \`scripts/collect-chaos-report.sh\` забирает из Grafana аннотации прогона с тегами \`sg\` и \`nlb\`"
  echo "(isolate/restore пустого SG по node group или disable-zones/enable-zones на NLB). Окно \`isolate\`"
  echo "строится по фактическому интервалу из \`.state/chaos-events.tsv\`: \`isolate-zone.sh\` пишет start,"
  echo "\`restore-zone.sh\` — end в момент фактического восстановления, а аннотация isolate остаётся открытой"
  echo "до restore; пары start/end из аннотаций — запасной вариант для старых прогонов. Для каждого события"
  echo "скрипт запрашивает в VictoriaMetrics метрики эффекта и считает \`pre\`-окно (равное событию, непосредственно перед ним)"
  echo "и \`event\`-окно. Порог «существенное изменение» не задан — значение трактуется по форме кривой, как в README."
  echo
  echo "Колонка **Дашборд → панель** указывает, в каком дашборде и на какой панели видна метрика события;"
  echo "ссылка на дашборд открывается за окно \`pre + event\`. Колонка **График** — ссылка на Grafana Explore"
  echo "(datasource \`$DS_UID\`) с теми же метриками за то же окно. Оба набора метрик задаёт \`effect_metrics\`"
  echo "и они совпадают по построению. \`Вывод\` и раздел «Ключевые находки» дописывает AI по \`analysis.tsv\` и"
  echo "графикам, но **называет только те метрики, что входят в набор события** — иначе упоминание останется"
  echo "без ссылки. Если нужного показателя нет среди метрик события — сначала добавить его в \`effect_metrics\`,"
  echo "\`expr_of\` и \`dashboard_panel\`, затем ссылаться в тексте."
  echo
  echo "> Оговорка: baseline ошибок у loadgen обычно нулевой, рост с нуля даёт \`inf%\`. Низкоуровневые метрики ES"
  echo "> (\`es_nodes\`, \`es_docs_load\`) дискретны и в коротких SG-окнах дают артефакты — читать как «данных мало»."
  echo
  echo "## Сводка по аннотациям"
  echo
  for kind in sg nlb; do
    if [ "$kind" = sg ]; then
      echo "### Смена security group (зона \`$ZONES\`)"
    else
      echo "### Отключение зоны на NLB (зона \`$ZONES\`)"
    fi
    echo
    echo "| # | Аннотация | Дашборд → панель | График | Вывод |"
    echo "|---|---|---|---|---|"
    tail -n +2 "$OUT_DIR/windows.tsv" | sort -t$'\t' -k6,6 | while IFS=$'\t' read -r idx ekind _zone scope action _start end pre_start _pre_end; do
      [ -z "${idx:-}" ] && continue
      [ "$ekind" = "$kind" ] || continue
      metric_list="$(effect_metrics "$kind" "$scope" "$action")"
      # shellcheck disable=SC2086
      printf '| %s | %s | %s | %s | _заполняет AI_ |\n' "$idx" "$(label_for "$kind" "$action" "$scope")" "$(where_cell "$pre_start" "$end" $metric_list)" "$(link_for "$idx" "$pre_start" "$end" $metric_list)"
    done
    echo
  done
  echo "## Ключевые находки"
  echo
  echo "_Заполняет AI по \`analysis.tsv\` и графикам: основной вклад изоляции, связность, сохранность данных._"
  echo
  echo "## Сверка \`bulk_ok\` с \`_count\` индекса \`load\`"
  echo
  if [ -f "$OUT_DIR/conservation.tsv" ] && [ "$(wc -l < "$OUT_DIR/conservation.tsv")" -gt 1 ]; then
    echo "| Метрика | Первое значение | Последнее значение | Прирост |"
    echo "|---|---|---|---|"
    tail -n +2 "$OUT_DIR/conservation.tsv" | while IFS=$'\t' read -r metric _fts first _lts last delta; do
      printf "| \`%s\` | %s | %s | %s |\n" "$metric" "$first" "$last" "$delta"
    done
    echo
    echo "Прирост \`loadgen_bulk_ok_total\` — подтверждённые приложением документы; прирост \`es_docs_load\` — первичные документы индекса \`load\` по экспортёру. На интервале с изоляцией сумма \`loadgen_bulk_ok_total\` может падать из-за пропажи скрейпа подов в отрезанной зоне, а \`es_docs_load\` может запаздывать на шаг скрейпа, поэтому сравнение приростов на границах окна не доказывает потерю документов — сохранность проверяется по ID через \`_mget\`."
  else
    echo "_Нет данных \`conservation.tsv\` — сверка не собрана._"
  fi
  echo
  echo "## Проверка документов по ID"
  echo
  VERIFY_TSV="${VERIFY_IDS_TSV:-$ROOT/.state/verify-load-ids.tsv}"
  VERIFY_ZONES_TSV="${VERIFY_IDS_ZONES_TSV:-$ROOT/.state/verify-load-ids-zones.tsv}"
  if [ -f "$VERIFY_TSV" ] && [ "$(wc -l < "$VERIFY_TSV")" -gt 1 ] \
     && head -n1 "$VERIFY_TSV" | grep -q 'confirmed_unique'; then
    echo "Результат \`scripts/verify-load-ids.sh\` (журнал попыток loadgen, проверка через \`_mget\`):"
    echo
    echo "| Категория журнала | Уникальных ID | Найдено | Потеряно | Примечание |"
    echo "|---|---|---|---|---|"
    awk -F'\t' '
      NR == 1 { for (i = 1; i <= NF; i++) col[$i] = i; next }
      {
        printf "| Подтверждённые (`id`) | %s | %s | %s | дублей строк с тем же ID: %s |\n",
          $col["confirmed_unique"], $col["confirmed_found"], $col["confirmed_missing"], $col["duplicate_id_lines"]
        printf "| Неоднозначные (`ambiguous`) | %s | %s | %s | из них потом подтверждены с тем же `_id`: %s |\n",
          $col["ambiguous_unique"], $col["ambiguous_found"], $col["ambiguous_missing"], $col["ambiguous_also_confirmed"]
        printf "| Ошибочные (`err`) | %s | %s | %s | явная ошибка после всех ретраев; для таймаутов/обрывов входит в `ambiguous` |\n",
          $col["err_unique"], $col["err_found"], $col["err_missing"]
        printf "\nВсего документов в индексе `load` по `_count`: %s.\n", $col["es_count"]
      }
    ' "$VERIFY_TSV"
    if [ -f "$VERIFY_ZONES_TSV" ] && [ "$(wc -l < "$VERIFY_ZONES_TSV")" -gt 1 ]; then
      echo
      echo "### По зонам клиента (из журнала loadgen)"
      echo
      echo "| Зона | Подтверждено | Неоднозначно | Ошибок |"
      echo "|---|---|---|---|"
      tail -n +2 "$VERIFY_ZONES_TSV" | awk -F'\t' '{printf "| %s | %s | %s | %s |\n", $1, $2, $3, $4}'
    fi
    echo
    echo "Повторная отправка с тем же \`_id\` не создаёт дублей; \`duplicate_id_lines\` показывает повторные подтверждения одного ID в журнале. Неоднозначные ID (\`ambiguous\`) могли записаться до таймаута/обрыва — их наличие в индексе ожидаемо. Проверка охватывает журнал того интервала, за который собран журнал (\`--since-time\` или \`--journal-file\`)."
  else
    echo "_Нет данных \`verify-load-ids.sh\` — проверка по ID не собиралась._"
  fi
  echo
  echo "## Замечания к качеству данных"
  echo
  echo "- Короткие SG-окна (30–60 c) при \`STEP_QUERY=30\` дают 1–2 точки на метрику — низкоуровневые метрики ES шумные."
  echo "- Для повторного прогона отчёта задавать \`RUN_FROM\` = epoch начала прогона."
} > "$REPORT"

echo "отчёт: $REPORT"
