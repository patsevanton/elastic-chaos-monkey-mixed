# Развёртывание инфраструктуры: Terraform

Два Yandex Managed Kubernetes 1.35 в одной VPC. `elastic`: шесть node group, master 2 vCPU / 4 ГБ (по одной ноде в зоне) и data 4 vCPU / 16 ГБ (по две ноды в зоне) в `ru-central1-a`/`d`/`f`. `app`: три node group 4 vCPU / 16 ГБ, по одной в тех же зонах. Ноды preemptible, без публичного IP. Загрузочные диски и PVC — HDD (`network-hdd` / `yc-network-hdd`) в зонах `a` и `d`; в зоне `f` квота HDD исчерпана, поэтому ноды зоны `f` на SSD с загрузочным диском 32 ГиБ, PVC Elasticsearch в `f` — `yc-network-ssd`, PVC vmstorage, vmselect и PostgreSQL (CNPG) — `yc-network-ssd` во всех зонах. Исключение: API master обоих кластеров — внешний endpoint (`public_ip = true` в `terraform/k8s.tf`/`terraform/k8s-app.tf`), осознанное решение для доступа с ноутбука. Egress приватных подсетей — один NAT Gateway. Публичные IP только у внешних NLB Traefik. Между кластерами — internal NLB Traefik.

Service account: `elastic-chaos-monkey`.

## Сеть

Подсети `10.0.1.0/24` (`a`), `10.0.2.0/24` (`f`), `10.0.3.0/24` (`d`) общие.

Reserved internal IP в подсети `a`: Traefik `elastic` `10.0.1.33`, Traefik `app` `10.0.1.34`, `vminsert` `10.0.1.35`. Публичные IP: внешний NLB Traefik `app` и `elastic`.

## Публичный доступ

Браузер → внешний NLB Traefik → entrypoint `public` → Ingress. `app`: Grafana, `grafana.<IP>.sslip.io`. `elastic`: Kibana, `kibana.<IP>.sslip.io`. Elasticsearch снаружи не публикуется: его Ingress на entrypoint `web` внутреннего NLB.

## Traefik

Chart **43.3.0**, 3 реплики. На каждом кластере два Service: internal NLB (`web`) и внешний NLB (`public`). Кластер `elastic`: `traefik-elastic-values.yaml`. Кластер `app`: `traefik-app-values.yaml`.

## VictoriaMetrics

Оба кластера, namespace `vmks`, chart **0.100.2**. `app`: Grafana 3 реплики, строго по одной в каждой зоне (`required` podAntiAffinity по `topology.kubernetes.io/zone`), снаружи через публичный NLB Traefik, VMCluster RF=3, vmstorage 30 ГиБ (SSD). `elastic`: тот же chart без Grafana — CRD оператора для `VMAgent`. Control-plane scrape и recording-правила выключены в обоих. `vminsert` публикуется Service `vminsert-nlb` на `10.0.1.35:8480`. vmagent кластера `elastic` пишет туда remote write, не в vmagent `app`.

Стандартные Prometheus CRD (`monitoring.coreos.com/v1`) ставит чарт `prometheus-community/prometheus-operator-crds` **34.0.0** в оба кластера (namespace `monitoring`) — до чартов, которые рендерят `ServiceMonitor` (Traefik, goldpinger, prometheus-elasticsearch-exporter). Сам prometheus-operator не ставится: `ServiceMonitor` собирает конвертер VM-оператора. Метрики Elasticsearch отдаёт helm-чарт `prometheus-community/prometheus-elasticsearch-exporter` **8.3.0** в кластере `elastic` (3 реплики, `serviceMonitor.enabled: true`).

## Изоляция зоны

Пустой SG `zone-isolation` и четыре NLB стенда. `lifecycle.ignore_changes` на `security_group_ids` у всех девяти node group. Переключение только `./scripts/isolate-zone.sh` / `./scripts/restore-zone.sh`. State: `.state/zone-isolate.env` (`METHOD`, SG или id NLB).

Два метода:

- `--method sg` (по умолчанию) — `isolate-zone.sh` ставит пустой SG `zone-isolation` на `elastic-master-*`, `elastic-data-*` и `app-*` этой зоны. VM остаётся `RUNNING`, зона остаётся в балансировщиках, а трафик из неё снимает health-check NLB по нодам. `restore-zone.sh` возвращает сохранённые SG. `yc managed-kubernetes node-group update` меняет security group на живой VM, не пересоздавая узел (hot-replace), поэтому отдельно проверять пересоздание не нужно. Применение SG к трём node group зоны идёт параллельно: три `yc node-group update` в фоне, скрипты ждут все три.
- `--method nlb-disable` — `isolate-zone.sh` ищет id четырёх NLB по `listeners[].address` (`Traefik elastic` 10.0.1.33, `vminsert` 10.0.1.35, `Traefik app` 10.0.1.34, внешний `Traefik app`) и параллельно вызывает `yc load-balancer network-load-balancer disable-zones` с `--duration`, равным `--nlb-hold` (по умолчанию 180 с, округляется вверх до минут). Узлы и поды не меняются: отказ только в доставке трафика через NLB, ноды остаются `Ready`. `restore-zone.sh` параллельно вызывает `enable-zones` для всех id из state; перед вызовом проверяет `disable_zone_statuses` — зона могла вернуться сама по `--duration`, это не сбой восстановления; no-op `enable-zones` на уже включённой зоне тоже не роняет restore.

При ошибке или Ctrl-C на любом шаге `isolate-zone.sh` сам вызывает `restore-zone.sh` и откатывает зону (state сохраняется, только если откат не удался). Правило «не чаще раза в 2 минуты» действует на один NLB; вызовы для разных NLB идут параллельно.

## Аннотации Grafana

Изоляция отмечается аннотациями в Grafana (`scripts/annotate-grafana.sh`, `POST /api/annotations`, basic-auth `admin` + secret `vmks-grafana`). `isolate-zone.sh`/`restore-zone.sh` ставят пару start/end на каждую изменяемую node group (тег `sg`) или каждый NLB (тег `nlb`). Теги события: `sg`/`nlb`, `isolate`, зона, scope (node group или id NLB), `start`/`end`. `collect-chaos-report.sh` различает kind `sg` и `nlb` в `windows.tsv`, `make-chaos-report.sh` выводит их отдельными разделами с одинаковым набором `effect_metrics`. Дашборды (`cilium-node-latency`, `elasticsearch-cluster`, `elastic-loadgen-app`, `goldpinger`) показывают их слоем «Chaos» (фильтр по тегам `chaos`, `sg`, `nlb`; аннотации изоляции ставятся с тегом `sg` или `nlb`).

## Установка стенда с нуля

Конфигурация Terraform лежит в `terraform/`, поэтому команды запускаются с `-chdir=terraform` из корня репозитория. Сгенерированные из `*.yaml.tftpl` values-файлы (`vmks-values.yaml`, `traefik-elastic-values.yaml`, …) пишутся в корень репозитория: оттуда их читают helm-команды.

1. **Terraform.** Стенд может быть собран или не собран: `terraform apply` идемпотентен.

   ```bash
   export TF_VAR_folder_id=<folder id>
   terraform -chdir=terraform init && terraform -chdir=terraform apply
   ```

2. **kubeconfig.** После `destroy`/`apply` контексты всегда перезаписывать — прежние endpoint'ы перестают работать.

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

4. **Prometheus CRD.** Ставится **до** Traefik, goldpinger, exporter и vmks: их чарты рендерят `ServiceMonitor` (Traefik 43.3.0 на чистом кластере без CRD падает с `You have to deploy monitoring.coreos.com/v1 first`).

   ```bash
   helm --kube-context app upgrade --install prometheus-operator-crds \
       prometheus-community/prometheus-operator-crds \
       --namespace monitoring --create-namespace \
       --wait --version 34.0.0 --timeout 5m
   helm --kube-context elastic upgrade --install prometheus-operator-crds \
       prometheus-community/prometheus-operator-crds \
       --namespace monitoring --create-namespace \
       --wait --version 34.0.0 --timeout 5m
   ```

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
10. **goldpinger 1.2.0** в оба контекста (образ `bloomberg/goldpinger:3.11.5`), затем `manifests/exporter/cilium-scrape.yaml` в оба контекста — три `VMServiceScrape`: `cilium-agent`, `cilium-operator`, `cilium-hubble`. `ServiceMonitor` goldpinger включён в values.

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

    Ресурс `Namespace` в чарт не входит: helm сам создаёт namespace по `--create-namespace`. Если объявить `Namespace` в шаблоне, установка с `--create-namespace` падает с `namespaces "load" already exists`, а без него — с `namespaces "load" not found`.

### Проверка после установки

- Поды обоих кластеров: нет вне `Running`/`Completed`.
- ES: `kubectl --context elastic -n elastic get elasticsearch elastic` — `HEALTH green`, 9 нод; Kibana — green.
- Индекс: `kubectl --context elastic -n elastic exec elastic-es-master-a-0 -- curl -s 'localhost:9200/load/_settings?pretty'` — 1 primary / 2 replica.
- loadgen: 60/60 Ready; логи `kubectl --context app -n load logs -l app=loadgen` — без `ensureIndex: … retry`.
- vmks в `app`: у подов grafana, vmstorage, vmselect, vminsert, vmagent, kube-state-metrics, node-exporter и оператора задан `priorityClassName: vmks-critical`.
- Коннект до публичных IP из `terraform -chdir=terraform output public_ips_csv`: внешние NLB отвечают (404 на корне — норма), API master — `https://<ip>:443/healthz` = 200; Ingress kibana/grafana — 302.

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

В контексте `elastic` (ES живёт там), helm-чарт `prometheus-community/prometheus-elasticsearch-exporter` **8.3.0** с `-f elasticsearch-exporter-values.yaml`: 3 реплики с spread по зонам, `es.uri` на `elastic-es-http.elastic.svc:9200`, `serviceMonitor.enabled: true`. Deployment в манифестах отсутствует.

```bash
helm --kube-context elastic upgrade --install elasticsearch-exporter \
    prometheus-community/prometheus-elasticsearch-exporter \
    --namespace elastic \
    --wait --version 8.3.0 --timeout 5m \
    -f elasticsearch-exporter-values.yaml
```
