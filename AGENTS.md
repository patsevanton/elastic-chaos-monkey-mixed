# Правила

- В зоне `e` квота HDD — 20 ГиБ на всю зону (`compute.hddDisks.size.ru-central1-e`), поэтому там только SSD: загрузочные диски нод 32 ГиБ `network-ssd`, PVC Elasticsearch в `e` — `yc-network-ssd`, PVC vmstorage — `yc-network-ssd` во всех зонах. В `a` и `d` всё остаётся на HDD.
- Зона только `ru-central1-a`. Изоляция (`isolate-zone.sh`/`restore-zone.sh`) и прогон (`chaos-run.sh`) выполняются исключительно для неё; скрипты отказываются работать с `d`/`e`. Методы: `--method sg` (по умолчанию, пустой SG на три node group) и `--method nlb-disable` (`disable-zones` на всех четырёх NLB стенда, `--nlb-hold` по умолчанию 180 с, duration округляется вверх до минут). `restore-zone.sh` возвращает зону по методу и id из state; при ошибке или Ctrl-C `isolate-zone.sh` откатывает зону сам.
- Единственный класс методов сбоя — изоляция зоны (`--method sg` или `--method nlb-disable`) через `isolate-zone.sh`/`restore-zone.sh`; других манифестов хаоса в репозитории нет.
- После прогона хаоса — отчёт о влиянии всех аннотаций в `docs/chaos-report-<дата>.md`. Сбор данных: `RUN_FROM=<epoch начала прогона> ZONES=ru-central1-a ./scripts/collect-chaos-report.sh` (пишет `windows.tsv` и `analysis.tsv` в `.state/chaos-report-<дата>/` и **сам вызывает `scripts/make-chaos-report.sh`**, который детерминированно создаёт `docs/chaos-report-<дата>.md`). Представление отчёта: колонка «Дашборд → панель» — ссылка на дашборд Grafana за окно `pre + event` и перечень панелей, на которых видна метрика события (соответствие метрика → дашборд/панель задаёт карта `dashboard_panel` в `make-chaos-report.sh`); колонка «График» — ссылка на Grafana Explore (datasource `VictoriaMetrics`) с теми же метриками за то же окно, поэтому текст и график совпадают по построению; колонки «Вывод» и раздел «Ключевые находки» дописывает AI по `analysis.tsv` и графикам. Колонки «Эффект» в отчёте нет. Метрики на событие задаёт `effect_metrics` в `make-chaos-report.sh` — единый набор для любой смены SG (ошибки/успехи/rps loadgen, задержки, здоровье ES и шарды, `es_docs_load`, `es_index_ms`/`es_search_ms`, связность goldpinger/cilium). «Дашборд → панель» и «График» строятся по этому набору и совпадают по построению: AI в «Выводе» и «Ключевые находки» называет только метрики из набора события, иначе упоминание останется без ссылки; новый показатель сначала добавляется в `effect_metrics`, `expr_of` и `dashboard_panel`. Порог значимости не задан — по форме кривой.
- Зону ломать только `./scripts/isolate-zone.sh`, чинить только `./scripts/restore-zone.sh`. Power-off VM (`yc compute instance stop`) — не наш сценарий.
- `terraform apply` для переключения изоляции не применять: SG переключается CLI, иначе apply «чинит» эксперимент. Контракт — в [INFRASTRUCTURE.md](INFRASTRUCTURE.md).
- Стенд может быть собран, а может быть не собран. `terraform apply` идемпотентен: если стенд уже стоит — `No changes`, если нет — создаёт. Запускать нужно всегда.
- `./scripts/apply-eck.sh` (и манифест ECK) можно применять повторно: при неизменных шаблонах это no-op. Пересоздаёт ноды и PVC только при правке `nodeSets` (переименование/удаление nodeSet, уменьшение `count`, смена имени volume claim) или при удалении CR `Elasticsearch`.
- `./scripts/apply-cnpg.sh` можно применять повторно: при неизменном `manifests/cnpg/cluster.yaml` это no-op. Ставит оператор CNPG (chart 0.30.0) и кластер `pg-grafana` в namespace `vmks`; Grafana использует его как БД (аннотации, пользователи, сессии), поэтому скрипт надо прогнать до `helm -f vmks-values.yaml`. Namespace у CR `Cluster` неизменяем — при смене namespace пересоздавать CR; PVC при удалении CR пропадают (storageClass `Delete`).
- В методе `sg` `yc managed-kubernetes node-group update` меняет security group на живой VM, не пересоздавая узел (hot-replace), поэтому проверять пересоздание отдельным шагом не нужно. Применение SG к трём node group зоны (`elastic-master-*`, `elastic-data-*`, `app-*`) в `isolate-zone.sh`/`restore-zone.sh` идёт параллельно (три `yc node-group update` в фоне), скрипты ждут все три и падают, если хоть один не удался.
- `disable-zones` — метод `nlb-disable`: выключается зона на всех четырёх NLB трафика стенда (Traefik `elastic`, `vminsert` кластера `app`, Traefik `app`, `traefik-public` кластера `app`), иначе часть трафика продолжит идти. Id NLB ищутся по `listeners[].address` через `yc load-balancer network-load-balancer list`; вызовы `disable-zones`/`enable-zones` для разных NLB идут параллельно, лимит «не чаще раза в 2 минуты» действует на каждый NLB отдельно. При `Rate limit exceeded` скрипты ждут 30 с и повторяют, при конфликте операций на общих target group — 5 с; state хранит `METHOD` и id NLB; `restore-zone.sh` перед `enable-zones` проверяет `disable_zone_statuses` (зона могла вернуться сама по `--duration` — это не сбой восстановления), а no-op `enable-zones` на уже включённой зоне не роняет restore. Аннотации Grafana: тег `sg` для SG, тег `nlb` для NLB; `collect-chaos-report.sh` и `make-chaos-report.sh` различают события по kind (`sg`/`nlb`), метрики у них общие (`effect_metrics`).
- loadgen `ensureIndex` создаёт индекс `load` (1 primary / 2 replica, константы `indexShards`/`indexReplicas` в `loadgen/main.go`) бесконечным retry до готовности ES; при `resource_already_exists_exception` логирует в stderr и доводит реплики через `_settings`. После старта подов обязательно проверить логи (`kubectl --context app -n load logs -l app=loadgen`): при регулярных `ensureIndex: … retry` разобраться, почему ES/индекс недоступен, и не игнорировать.
- Размещение стенда (внутренние факты, в README не дублируются): три зоны `ru-central1-a`/`d`/`e`; `elastic` — 3 master (по одной в зоне) + 6 data (по две в зоне), `app` — 3 worker (по одной в зоне). Ноды k8s preemptible и без публичного IP; исключение — API master обоих кластеров: внешний endpoint (`public_ip = true` в `terraform/k8s.tf`/`terraform/k8s-app.tf`), осознанное решение для доступа с ноутбука, не нарушение правила.
- Стандартные Prometheus CRD (`monitoring.coreos.com/v1`) ставятся чартом `prometheus-community/prometheus-operator-crds` (33.0.2) в оба контекста **до** чартов, которые рендерят `ServiceMonitor` (Traefik, goldpinger, prometheus-elasticsearch-exporter). Сам prometheus-operator не ставится: `ServiceMonitor` собирает конвертер VM-оператора (в `victoria-metrics-k8s-stack` `victoria-metrics-operator.operator.disable_prometheus_converter: false`), преобразуя их в `VMServiceScrape`.
- Манифесты проверяются без кластера: `./scripts/validate-manifests.sh` — тот же набор, что CI гоняет на каждый pull request (`.github/workflows/checks.yml`). `kubeconform -strict` проверяет `manifests/` и рендер `helm template loadgen/chart` по схемам Kubernetes 1.35 и CRD-схемам из `datreeio/CRDs-catalog`, затем `yamllint` (`.yamllint`) проверяет стиль. Нужны `helm`, `kubeconform` 0.8.0, `yamllint` 1.37.1 и сеть; кластер не нужен. Ресурс без схемы в каталоге уходит в `skipped` — гейт стоит на `invalid = 0`. `loadgen/chart/templates/deploy.yaml` — Go-шаблон: его покрывает kubeconform по рендеру, yamllint смотрит только `Chart.yaml`, `values.yaml` и `manifests/`.

# Установка стенда с нуля

Требования: `yc` CLI, Terraform ≥ 1.3, `kubectl`, Helm ≥ 3, `jq`, `curl`, `envsubst`.

1. **Terraform.** Конфигурация лежит в [`terraform/`](terraform), команды запускаются из корня репозитория с `-chdir=terraform`. Стенд может быть собран или не собран: `terraform apply` идемпотентен.

   ```bash
   export TF_VAR_folder_id=<folder id>
   terraform -chdir=terraform init && terraform -chdir=terraform apply
   ```

2. **kubeconfig.** После `destroy`/`apply` контексты всегда перезаписывать — старые endpoint'ы мертвы.

   ```bash
   eval "$(terraform -chdir=terraform output -raw elastic_credentials_command)"
   eval "$(terraform -chdir=terraform output -raw app_credentials_command)"
   ```

3. **Helm-репозитории.** Traefik и vmks тянутся по OCI, `helm repo add` им не нужен.

   ```bash
   helm repo add elastic https://helm.elastic.co
   helm repo add goldpinger https://bloomberg.github.io/goldpinger
   helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
   helm repo update
   ```

4. **Prometheus CRD** — раздел «Установка Prometheus CRD» ниже. Ставится **до** Traefik, goldpinger, exporter и vmks: их чарты рендерят `ServiceMonitor` (Traefik 43.3.0 на чистом кластере без CRD падает с `You have to deploy monitoring.coreos.com/v1 first`).
5. **Traefik 43.3.0** в оба контекста: `-f traefik-elastic-values.yaml` в `elastic`, `-f traefik-app-values.yaml` в `app`. `ServiceMonitor` включён в values, отдельный манифест скрейпа не нужен.

   ```bash
   helm --kube-context elastic upgrade --install traefik oci://ghcr.io/traefik/helm/traefik \
     --namespace traefik --create-namespace --version 43.3.0 \
     -f traefik-elastic-values.yaml
   helm --kube-context app upgrade --install traefik oci://ghcr.io/traefik/helm/traefik \
     --namespace traefik --create-namespace --version 43.3.0 \
     -f traefik-app-values.yaml
   ```

6. **PriorityClass для vmks.** Компонентам мониторинга нужен класс `vmks-critical` (value 1000000) — выше Elasticsearch (`high`, 4000) и нагрузки loadgen (0), чтобы мониторинг не вытеснялся при давлении. Класс создаётся в контексте `app` отдельной командой **до** `helm` vmks, иначе поды vmks останутся `Pending`. Класс `high` для Elasticsearch применяет `./scripts/apply-eck.sh` в контексте `elastic`.

   ```bash
   kubectl --context app apply -f manifests/vmks/priorityclass.yaml
   ```

7. **VictoriaMetrics** — раздел «Установка VictoriaMetrics» ниже: сначала namespace `vmks` и `./scripts/apply-cnpg.sh` в `app`, затем `helm`, затем internal NLB `vminsert`.
8. **ECK 3.6.0** в `elastic`: оператор, затем манифесты ECK и Kibana. `apply-eck.sh` можно применять повторно — при неизменных `nodeSets` это no-op.

   ```bash
   helm --kube-context elastic upgrade --install elastic-operator elastic/eck-operator \
     --namespace elastic-system --create-namespace --version 3.6.0 --set replicaCount=3
   ./scripts/apply-eck.sh
   ```

9. **prometheus-elasticsearch-exporter 8.3.0** — раздел «Установка prometheus-elasticsearch-exporter» ниже.
10. **goldpinger 1.2.0** в оба контекста (образ `bloomberg/goldpinger:3.11.5`), затем `manifests/exporter/cilium-scrape.yaml` в оба контекста. `ServiceMonitor` goldpinger включён в values.

    ```bash
    helm --kube-context app upgrade --install goldpinger goldpinger/goldpinger \
      --namespace goldpinger --create-namespace \
      --version 1.2.0 -f goldpinger-values.yaml
    helm --kube-context elastic upgrade --install goldpinger goldpinger/goldpinger \
      --namespace goldpinger --create-namespace \
      --version 1.2.0 -f goldpinger-values.yaml
    kubectl --context app apply -f manifests/exporter/cilium-scrape.yaml
    kubectl --context elastic apply -f manifests/exporter/cilium-scrape.yaml
    ```

11. **loadgen** в `app`: образ `ghcr.io/patsevanton/elastic-chaos-monkey-mixed`, тег в `loadgen/chart/values.yaml`, собирается workflow `.github/workflows/docker.yml`.

    ```bash
    helm --kube-context app upgrade --install loadgen loadgen/chart \
      --namespace load --create-namespace
    ```

### Проверка после установки

- Поды обоих кластеров: нет вне `Running`/`Completed`.
- ES: `kubectl --context elastic -n elastic get elasticsearch elastic` — `HEALTH green`, 9 нод; Kibana — green.
- Индекс: `kubectl --context elastic -n elastic exec elastic-es-master-a-0 -- curl -s 'localhost:9200/load/_settings?pretty'` — 1 primary / 2 replica.
- loadgen: 60/60 Ready; логи `kubectl --context app -n load logs -l app=loadgen` — без `ensureIndex: … retry`.
- vmks в `app`: у подов grafana, vmstorage, vmselect, vminsert, vmagent, kube-state-metrics, node-exporter и оператора задан `priorityClassName: vmks-critical`.
- Коннект до публичных IP из `terraform -chdir=terraform output public_ips_csv`: внешние NLB отвечают (404 на корне — норма), API master — `https://<ip>:443/healthz` = 200; Ingress kibana/grafana — 302.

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

# Установка prometheus-elasticsearch-exporter

В контексте `elastic` (ES живёт там), helm-чарт `prometheus-community/prometheus-elasticsearch-exporter` **8.3.0** с `-f elasticsearch-exporter-values.yaml`: 3 реплики с spread по зонам, `es.uri` на `elastic-es-http.elastic.svc:9200`, `serviceMonitor.enabled: true`. Deployment в манифестах больше нет.

```bash
helm --kube-context elastic upgrade --install elasticsearch-exporter \
    prometheus-community/prometheus-elasticsearch-exporter \
    --namespace elastic \
    --wait --version 8.3.0 --timeout 5m \
    -f elasticsearch-exporter-values.yaml
```
