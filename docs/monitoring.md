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

Изоляция отмечается аннотациями в Grafana (`scripts/annotate-grafana.sh`, `POST /api/annotations`, basic-auth `admin` + secret `vmks-grafana`). `isolate-zone.sh`/`restore-zone.sh` ставят пару start/end на каждую изменяемую node group (тег `sg`) или каждый NLB (тег `nlb`). Теги события: `sg`/`nlb`, `isolate`, зона, scope (node group или id NLB), `start`/`end`. `collect-chaos-report.sh` различает kind `sg` и `nlb` в `windows.tsv`, `make-chaos-report.sh` выводит их отдельными разделами с одинаковым набором `effect_metrics`. Дашборды (`cilium-node-latency`, `elasticsearch-cluster`, `elastic-loadgen-app`, `goldpinger`) показывают их слоем «Chaos» (фильтр по тегам `chaos`, `sg`, `nlb`; аннотации изоляции ставятся с тегом `sg` или `nlb`).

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

По умолчанию чарт ставит CRD оператора (`operator.victoriametrics.com/v1beta1`) из своего каталога `crds/`: helm создаёт их один раз при `install` и на `upgrade` не трогает, метаданных владения релизом у них нет. Параметр `victoria-metrics-operator.crds.plain: false` переводит CRD в шаблоны чарта, и тогда `helm upgrade` обновляет их вместе с чартом. Проверено на стенде:

- **свежая установка сразу с `crds.plain: false` не работает**: чарт рендерит и CRD, и кастомные ресурсы (`VMAgent`, `VMCluster`, `VMServiceScrape`, …) в одном релизе, а на момент сборки манифеста CRD ещё не зарегистрированы — `Error: unable to build kubernetes objects from release manifest: … no matches for kind "VMAgent" … ensure CRDs are installed first`;
- **на существующем релизе `helm upgrade --set victoria-metrics-operator.crds.plain=false`** падает с `invalid ownership metadata`: CRD из `crds/` не принадлежат релизу;
- после усыновления CRD релизу обновление работает. Один раз на кластер:

  ```bash
  for crd in $(kubectl --context app get crd -o name | grep operator.victoriametrics.com); do
    kubectl --context app label --overwrite "$crd" app.kubernetes.io/managed-by=Helm
    kubectl --context app annotate --overwrite "$crd" \
      meta.helm.sh/release-name=vmks meta.helm.sh/release-namespace=vmks
  done
  helm --kube-context app upgrade vmks \
    oci://ghcr.io/victoriametrics/helm-charts/victoria-metrics-k8s-stack \
    --namespace vmks --version 0.100.2 -f vmks-values.yaml \
    --set victoria-metrics-operator.crds.plain=false
  ```

  Дальше CRD обновляются обычным `helm upgrade` (проверено: `--set victoria-metrics-operator.crds.annotations.<ключ>=<значение>` доезжает до аннотаций CRD). То же для контекста `elastic` с `vmks-elastic-values.yaml`.

В values-файлах стенда `crds.plain` не выставляется намеренно: иначе ломается установка с нуля.

## Установка prometheus-elasticsearch-exporter

В контексте `elastic` (ES живёт там), helm-чарт `prometheus-community/prometheus-elasticsearch-exporter` **8.3.0** с `-f helm/elasticsearch-exporter-values.yaml`: 3 реплики с spread по зонам, `es.uri` на `elastic-es-http.elastic.svc:9200`, `serviceMonitor.enabled: true`. Deployment в манифестах отсутствует.

```bash
helm --kube-context elastic upgrade --install elasticsearch-exporter \
    prometheus-community/prometheus-elasticsearch-exporter \
    --namespace elastic \
    --wait --version 8.3.0 --timeout 5m \
    -f helm/elasticsearch-exporter-values.yaml
```
