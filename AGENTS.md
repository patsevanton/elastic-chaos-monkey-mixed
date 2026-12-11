# Правила

- В зоне `e` квота HDD — 20 ГиБ на всю зону (`compute.hddDisks.size.ru-central1-e`), поэтому там только SSD: загрузочные диски нод 32 ГиБ `network-ssd`, PVC Elasticsearch в `e` — `yc-network-ssd`, PVC vmstorage — `yc-network-ssd` во всех зонах. В `a` и `d` всё остаётся на HDD.
- Зона только `ru-central1-a`. Изоляция (`isolate-zone.sh`/`restore-zone.sh`) и прогон (`chaos-run.sh`) выполняются исключительно для неё; скрипты отказываются работать с `d`/`e`.
- In-cluster chaos (Chaos Mesh, pod-kill/network-loss/network-delay) из стенда убран. Единственный метод сбоя — изоляция зоны пустым SG на node group через `isolate-zone.sh`/`restore-zone.sh`; других манифестов хаоса в репозитории нет.
- После прогона хаоса — отчёт о влиянии всех аннотаций в `docs/chaos-report-<дата>.md`. Сбор данных: `RUN_FROM=<epoch начала прогона> ZONES=ru-central1-a ./scripts/collect-chaos-report.sh` (пишет `windows.tsv` и `analysis.tsv` в `.state/chaos-report-<дата>/` и **сам вызывает `scripts/make-chaos-report.sh`**, который детерминированно создаёт `docs/chaos-report-<дата>.md`). Представление отчёта: колонка «Дашборд → панель» — ссылка на дашборд Grafana за окно `pre + event` и перечень панелей, на которых видна метрика события (соответствие метрика → дашборд/панель задаёт карта `dashboard_panel` в `make-chaos-report.sh`); колонка «График» — ссылка на Grafana Explore (datasource `VictoriaMetrics`) с теми же метриками за то же окно, поэтому текст и график совпадают по построению; колонки «Вывод» и раздел «Ключевые находки» дописывает AI по `analysis.tsv` и графикам. Колонки «Эффект» в отчёте нет. Метрики на событие задаёт `effect_metrics` в `make-chaos-report.sh` — единый набор для любой смены SG (ошибки/успехи/rps loadgen, задержки, здоровье ES и шарды, `es_docs_load`, `es_index_ms`/`es_search_ms`, связность goldpinger/cilium). «Дашборд → панель» и «График» строятся по этому набору и совпадают по построению: AI в «Выводе» и «Ключевые находки» называет только метрики из набора события, иначе упоминание останется без ссылки; новый показатель сначала добавляется в `effect_metrics`, `expr_of` и `dashboard_panel`. Порог значимости не задан — по форме кривой.
- Зону ломать только `./scripts/isolate-zone.sh`, чинить только `./scripts/restore-zone.sh`. Power-off VM (`yc compute instance stop`) — не наш сценарий.
- `terraform apply` для переключения изоляции не применять: SG переключается CLI, иначе apply «чинит» эксперимент. Контракт — в [INFRASTRUCTURE.md](INFRASTRUCTURE.md).
- Стенд может быть собран, а может быть не собран. `terraform apply` идемпотентен: если стенд уже стоит — `No changes`, если нет — создаёт. Запускать нужно всегда.
- `./scripts/apply-eck.sh` (и манифест ECK) можно применять повторно: при неизменных шаблонах это no-op. Пересоздаёт ноды и PVC только при правке `nodeSets` (переименование/удаление nodeSet, уменьшение `count`, смена имени volume claim) или при удалении CR `Elasticsearch`.
- `./scripts/apply-cnpg.sh` можно применять повторно: при неизменном `manifests/cnpg/cluster.yaml` это no-op. Ставит оператор CNPG (chart 0.30.0) и кластер `pg-grafana` в namespace `vmks`; Grafana использует его как БД (аннотации, пользователи, сессии), поэтому скрипт надо прогнать до `helm -f vmks-values.yaml`. Namespace у CR `Cluster` неизменяем — при смене namespace пересоздавать CR; PVC при удалении CR пропадают (storageClass `Delete`).
- `yc managed-kubernetes node-group update` меняет security group на живой VM, не пересоздавая узел (hot-replace), поэтому проверять пересоздание отдельным шагом не нужно. Применение SG к трём node group зоны (`elastic-master-*`, `elastic-data-*`, `app-*`) в `isolate-zone.sh`/`restore-zone.sh` идёт параллельно (три `yc node-group update` в фоне), скрипты ждут все три и падают, если хоть один не удался.
- `disable-zones` пока не используется: изоляция зоны — только пустой SG на node group, зона остаётся в балансировщиках, а трафик из неё снимает автоматический health-check NLB по нодам. Если `disable-zones` вернут, помнить правило «не чаще раза в 2 минуты на NLB» и что выключать надо все NLB трафика зоны (Traefik `elastic`, `vminsert`, оба NLB Traefik `app`).
- loadgen `ensureIndex` создаёт индекс `load` (1 primary / 2 replica, константы `indexShards`/`indexReplicas` в `loadgen/main.go`) бесконечным retry до готовности ES; при `resource_already_exists_exception` логирует в stderr и доводит реплики через `_settings`. После старта подов обязательно проверить логи (`kubectl --context app -n load logs -l app=loadgen`): при регулярных `ensureIndex: … retry` разобраться, почему ES/индекс недоступен, и не игнорировать.
- Ноды k8s без публичного IP. Исключение: API master обоих кластеров — внешний endpoint (`public_ip = true` в `k8s.tf`/`k8s-app.tf`), это осознанное решение для доступа с ноутбука, не нарушение правила.
- Стандартные Prometheus CRD (`monitoring.coreos.com/v1`) ставятся чартом `prometheus-community/prometheus-operator-crds` (33.0.2) в оба контекста **до** чартов, которые рендерят `ServiceMonitor` (Traefik, goldpinger, prometheus-elasticsearch-exporter). Сам prometheus-operator не ставится: `ServiceMonitor` собирает конвертер VM-оператора (в `victoria-metrics-k8s-stack` `victoria-metrics-operator.operator.disable_prometheus_converter: false`), преобразуя их в `VMServiceScrape`.

# Установка Prometheus CRD

```bash
helm --kube-context app upgrade --install prometheus-operator-crds \
    prometheus-community/prometheus-operator-crds \
    --namespace monitoring --create-namespace \
    --wait --version 33.0.2 --timeout 5m
helm --kube-context elastic upgrade --install prometheus-operator-crds \
    prometheus-community/prometheus-operator-crds \
    --namespace monitoring --create-namespace \
    --wait --version 33.0.2 --timeout 5m
```

# Установка VictoriaMetrics

Оба контекста, namespace `vmks`, chart 0.100.1. `app` — полный стек и Grafana (`vmks-values.yaml`). `elastic` — тот же chart без Grafana (`vmks-elastic-values.yaml`): CRD оператора для `VMAgent` и `VMServiceScrape`.

Перед `helm` в контексте `app` создать namespace и поднять CNPG (Grafana хранит состояние в его PostgreSQL — до `helm` должны существовать оператор, кластер `pg-grafana` и секрет `pg-grafana-app`):

```bash
kubectl --context app create namespace vmks --dry-run=client -o yaml | kubectl --context app apply -f -
./scripts/apply-cnpg.sh
```

```bash
helm --kube-context app upgrade --install vmks \
    oci://ghcr.io/victoriametrics/helm-charts/victoria-metrics-k8s-stack \
    --namespace vmks --create-namespace \
    --wait --version 0.100.1 --timeout 15m \
    -f vmks-values.yaml
helm --kube-context elastic upgrade --install vmks \
    oci://ghcr.io/victoriametrics/helm-charts/victoria-metrics-k8s-stack \
    --namespace vmks --create-namespace \
    --wait --version 0.100.1 --timeout 15m \
    -f vmks-elastic-values.yaml
```

Traefik и goldpinger отдают `ServiceMonitor` через свои values (`metrics.prometheus.serviceMonitor.enabled`, `serviceMonitor.enabled`) — отдельные манифесты скрейпа не нужны. После `helm` в контексте `app` — internal NLB на `vminsert`:

```bash
NLB_SUBNET_ID="$(terraform output -raw nlb_subnet_id)" envsubst < manifests/vminsert/nlb.yaml \
  | kubectl --context app apply -f -
```

# Установка prometheus-elasticsearch-exporter

В контексте `elastic` (ES живёт там), helm-чарт `prometheus-community/prometheus-elasticsearch-exporter` **8.3.0** с `-f elasticsearch-exporter-values.yaml`: 3 реплики с spread по зонам, `es.uri` на `elastic-es-http.elastic.svc:9200`, `serviceMonitor.enabled: true`. Deployment в манифестах больше нет.

```bash
helm --kube-context elastic upgrade --install elasticsearch-exporter \
    prometheus-community/prometheus-elasticsearch-exporter \
    --namespace elastic \
    --wait --version 8.3.0 --timeout 5m \
    -f elasticsearch-exporter-values.yaml
```

Полный порядок установки стенда с нуля — в [docs/superpowers/plans/2026-09-30-elastic-chaos-total.md](docs/superpowers/plans/2026-09-30-elastic-chaos-total.md).
