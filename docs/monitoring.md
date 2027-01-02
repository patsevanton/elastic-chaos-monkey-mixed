# Мониторинг: VictoriaMetrics, CNPG, Grafana и скрейпы

![Мониторинг: от экспортёра до Grafana](monitoring-stack.svg)

## VictoriaMetrics

Оба кластера, namespace `vmks`, chart **0.100.2**. `app`: Grafana 3 реплики, строго по одной в каждой зоне (`required` podAntiAffinity по `topology.kubernetes.io/zone`), снаружи через публичный NLB Traefik, VMCluster RF=3, vmstorage 30 ГиБ (SSD). `elastic`: тот же chart без Grafana — CRD оператора для `VMAgent`. Control-plane scrape и recording-правила выключены в обоих. `vminsert` публикуется Service `vminsert-nlb` на `10.0.1.35:8480`. vmagent кластера `elastic` пишет туда remote write, не в vmagent `app`.

Стандартные Prometheus CRD (`monitoring.coreos.com/v1`) ставит чарт `prometheus-community/prometheus-operator-crds` **34.0.0** в оба кластера (namespace `monitoring`) — до чартов, которые рендерят `ServiceMonitor` (Traefik, goldpinger, prometheus-elasticsearch-exporter). Сам prometheus-operator не ставится: `ServiceMonitor` собирает конвертер VM-оператора. Метрики Elasticsearch отдаёт helm-чарт `prometheus-community/prometheus-elasticsearch-exporter` **8.3.0** в кластере `elastic` (3 реплики, `serviceMonitor.enabled: true`).

## Приоритет мониторинга (`vmks-critical`)

Мониторинг не должен падать раньше продукта, поэтому все компоненты vmks в `app` (Grafana, vmstorage, vmselect, vminsert, vmagent, kube-state-metrics, node-exporter, оператор) запускаются с `priorityClassName: vmks-critical`. Класс выше `high` у Elasticsearch и приоритета по умолчанию у loadgen, поэтому мониторинг вытесняется последним. Манифест — `manifests/vmks/priorityclass.yaml`, применяется в контекст `app` до `helm` vmks.

## Cilium и метки кластеров

Из Cilium скрейпятся три таргета — `manifests/exporter/cilium-scrape.yaml`: `cilium-agent` (`:9090`, метрики `cilium_*`, включая latency между узлами), `cilium-operator` (`:6942`, `cilium_operator_*`) и `hubble` (`:9091`, `hubble_*`). У `hubble-relay` только gRPC `:4245`, метрик он не отдаёт. Панелей под `cilium_operator_*` и `hubble_*` пока нет, метрики смотрятся через Explore.

Кластер в метриках обозначает один label — `cluster_name` (`app`/`elastic` из `externalLabels` vmagent). Свой label `cluster` у `elasticsearch_*` метрик (имя ES-кластера) снимается на скрейпе в [`../helm/elasticsearch-exporter-values.yaml`](../helm/elasticsearch-exporter-values.yaml): у него был второй смысл, а до первого ответа ES экспортёр писал туда `unknown_cluster`.

## Аннотации Grafana

Изоляция отмечается аннотациями в Grafana (`scripts/annotate-grafana.sh`, `POST /api/annotations`, basic-auth `admin` + secret `vmks-grafana`). `isolate-zone.sh`/`restore-zone.sh` ставят пару start/end на каждую изменяемую node group (тег `sg`) или каждый NLB (тег `nlb`). Аннотация `isolate … start` ставится в начале воздействия, а `isolate … end` — в `restore-zone.sh` в момент фактического восстановления; параллельно фактические интервалы пишутся в `.state/chaos-events.tsv`, и `collect-chaos-report.sh` строит окно `isolate` по ним (аннотации — запасной вариант для старых прогонов). Теги события: `sg`/`nlb`, `isolate`, зона, scope (node group или id NLB), `start`/`end`. `collect-chaos-report.sh` различает kind `sg` и `nlb` в `windows.tsv`, `make-chaos-report.sh` выводит их отдельными разделами с одинаковым набором `effect_metrics`. Дашборды (`cilium-node-latency`, `elasticsearch-cluster`, `elastic-loadgen-app`, `goldpinger`) показывают их слоем «Chaos» (фильтр по тегам `chaos`, `sg`, `nlb`; аннотации изоляции ставятся с тегом `sg` или `nlb`).

## Отчёт, сверка документов и проверка по ID

После прогона `RUN_FROM=<epoch> ZONES=ru-central1-a ./scripts/collect-chaos-report.sh` собирает окна событий и метрики, затем сам вызывает `scripts/make-chaos-report.sh`. Фактические интервалы изоляции берутся из `.state/chaos-events.tsv` (строки `epoch<TAB>kind<TAB>zone<TAB>scope<TAB>phase<TAB>iso_time`), которые пишут `isolate-zone.sh` и `restore-zone.sh`; аннотации Grafana остаются запасным вариантом для старых прогонов. Для сверки сохранности `collect-chaos-report.sh` пишет `.state/chaos-report-<дата>/conservation.tsv` с приростами `loadgen_bulk_ok_total` и `es_docs_load` на интервале событий, а `make-chaos-report.sh` выводит их в разделе «Сверка `bulk_ok` с `_count` индекса `load`».

Проверка конкретных документов по ID:

```bash
./scripts/verify-load-ids.sh --since-time 2027-01-01T00:00:00Z
RUN_FROM=<epoch> ZONES=ru-central1-a ./scripts/collect-chaos-report.sh
```

`make-chaos-report.sh` включает в отчёт раздел «Проверка документов по ID» с числами подтверждено/найдено/потеряно/дубли и разбивкой по зонам клиента, если `.state/verify-load-ids.tsv` собран заранее (пути можно переопределить `VERIFY_IDS_TSV`/`VERIFY_IDS_ZONES_TSV`).

Скрипт читает журнал loadgen трёх категорий: `id <id>` (подтверждённый `_bulk`), `ambiguous <id>` (таймаут/обрыв/битый ответ после отправки — документ мог записаться) и `err <id>` (явная ошибка после всех ретраев). Уникальные ID каждой категории проверяются в индексе `load` через `_mget` батчами по 1000; результат пишется в `.state/verify-load-ids.tsv` (`confirmed_unique`, `confirmed_found`, `confirmed_missing`, `duplicate_id_lines`, `ambiguous_unique`, `ambiguous_found`, `ambiguous_missing`, `ambiguous_also_confirmed`, `err_unique`, `err_found`, `err_missing`, `es_count`), а разбивка по зонам клиента — в `.state/verify-load-ids-zones.tsv` (`zone`, `confirmed`, `ambiguous`, `err`). Старый формат `--ids-file` (по одному ID в строке) поддерживается. Повторная отправка с тем же `_id` при ретрае не создаёт дублей, а `ambiguous_also_confirmed` показывает, сколько неоднозначных ID всё же дошли до индекса.

## Установка VictoriaMetrics

Оба контекста, namespace `vmks`, chart 0.100.2. `app` — полный стек и Grafana (`vmks-values.yaml`). `elastic` — тот же chart без Grafana (`vmks-elastic-values.yaml`): CRD оператора для `VMAgent` и `VMServiceScrape`.

Перед `helm` в контексте `app` создать namespace и поднять CNPG (Grafana хранит состояние в его PostgreSQL — до `helm` должны существовать оператор, кластер `pg-grafana` и секрет `pg-grafana-app`):

```bash
kubectl --context app create namespace vmks --dry-run=client -o yaml | kubectl --context app apply -f -
./scripts/apply-cnpg.sh
```

```bash
helm --kube-context app upgrade --install vmks \
    oci://ghcr.io/victoriametrics/helm-charts/victoria-metrics-k8s-stack \
    --namespace vmks --create-namespace \
    --wait --version 0.100.2 --timeout 15m \
    -f vmks-values.yaml
helm --kube-context elastic upgrade --install vmks \
    oci://ghcr.io/victoriametrics/helm-charts/victoria-metrics-k8s-stack \
    --namespace vmks --create-namespace \
    --wait --version 0.100.2 --timeout 15m \
    -f vmks-elastic-values.yaml
```

Traefik и goldpinger отдают `ServiceMonitor` через свои values (`metrics.prometheus.serviceMonitor.enabled`, `serviceMonitor.enabled`) — отдельные манифесты скрейпа не нужны. После `helm` в контексте `app` — internal NLB на `vminsert`:

```bash
NLB_SUBNET_ID="$(terraform -chdir=terraform output -raw nlb_subnet_id)" envsubst < manifests/vminsert/nlb.yaml \
  | kubectl --context app apply -f -
```

## Обновление CRD оператора VictoriaMetrics

По умолчанию чарт ставит CRD оператора (`operator.victoriametrics.com/v1beta1`) из своего каталога `crds/`: helm создаёт их один раз при `install` и на `upgrade` не трогает. Штатное обновление CRD включает блок:

```yaml
victoria-metrics-operator:
  crds:
    upgrade:
      enabled: true
      forceConflicts: true
```

При `install` и `upgrade` чарт запускает pre-install/pre-upgrade хук Job (`vmks-crds-upgrade-crds`): init-контейнер `busybox` распаковывает вшитый в чарт `crd.yaml.bz2` в `/tmp/crd.yaml`, затем контейнер `kubectl` применяет CRD командой `kubectl apply --server-side --force-conflicts --filename /tmp/crd.yaml`. `forceConflicts: true` обязателен: CRD из каталога `crds/` созданы field manager `helm`, а хук применяет их от `kubectl`; без флага server-side apply падает с конфликтом владения, Job уходит в `BackoffLimitExceeded`, и `helm upgrade` откатывается на хуке. Ключ должен быть с префиксом сабчарта `victoria-metrics-operator`, иначе Helm молча игнорирует настройку.

Блок добавлен в `terraform/vmks-values.yaml.tftpl` и `terraform/vmks-elastic-values.yaml.tftpl`, то есть в values обоих релизов VMKS (`app` и `elastic`). Проверено на стенде:

- **свежая установка `0.100.2` с этим блоком** проходит без ручного `kubectl apply` CRD; после неё в кластере есть CRD `vmestimators.operator.victoriametrics.com` с field manager `kubectl Apply`;
- **переход `0.99.1 → 0.100.2`** (`helm upgrade --version 0.100.2 -f vmks-values.yaml`): в `0.99.1` был 31 CRD без `vmestimators`, после upgrade появился `vmestimators.operator.victoriametrics.com`; существующие CRD получили field manager `kubectl Apply` и обновление `helm Update`, ручного adopt не потребовалось;
- **повторный upgrade той же версии `0.100.2`** тоже проходит через хук без конфликтов.

Старый обходной путь с `victoria-metrics-operator.crds.plain: false` не нужен: свежая установка с ним ломается (CRD и кастомные ресурсы рендерятся в одном релизе, и на сборке манифеста CRD ещё не зарегистрированы), а на существующем релизе он требует ручного adopt CRD (`managed-by=Helm` и аннотации `meta.helm.sh/release-*`). В values-файлах стенда `crds.plain` не выставляется.

## Установка prometheus-elasticsearch-exporter

В контексте `elastic` (ES живёт там), helm-чарт `prometheus-community/prometheus-elasticsearch-exporter` **8.3.0** с `-f helm/elasticsearch-exporter-values.yaml`: 3 реплики с spread по зонам, `es.uri` на `elastic-es-http.elastic.svc:9200`, `serviceMonitor.enabled: true`. Deployment в манифестах отсутствует.

```bash
helm --kube-context elastic upgrade --install elasticsearch-exporter \
    prometheus-community/prometheus-elasticsearch-exporter \
    --namespace elastic \
    --wait --version 8.3.0 --timeout 5m \
    -f helm/elasticsearch-exporter-values.yaml
```
