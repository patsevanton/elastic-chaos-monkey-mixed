# Стенд: сеть, Terraform и установка с нуля

Два Yandex Managed Kubernetes 1.35 в одной VPC. `elastic`: шесть node group, master 2 vCPU / 4 ГБ (по одной ноде в зоне) и data 4 vCPU / 16 ГБ (по две ноды в зоне) в `ru-central1-a`/`d`/`f`. `app`: три node group 4 vCPU / 16 ГБ, по одной в тех же зонах. Ноды preemptible, без публичного IP. Загрузочные диски нод — `network-hdd` в зонах `a` и `d`; в зоне `f` квота HDD исчерпана, поэтому ноды зоны `f` на SSD с загрузочным диском 32 ГиБ. PVC Elasticsearch, vmstorage, vmselect и PostgreSQL (CNPG) — `yc-network-ssd` во всех зонах. Если упрёмся в квоту HDD, нужно завести тикет на её увеличение. Исключение: API master обоих кластеров — внешний endpoint (`public_ip = true` в `terraform/k8s.tf`/`terraform/k8s-app.tf`), осознанное решение для доступа с ноутбука. Egress приватных подсетей — один NAT Gateway. Публичные IP только у внешних NLB Traefik. Между кластерами — internal NLB Traefik.

Service account: `elastic-chaos-monkey`.

![Стенд: сеть, зоны и точки входа](stand.svg)

## Сеть

Подсети `10.0.1.0/24` (`a`), `10.0.2.0/24` (`f`), `10.0.3.0/24` (`d`) общие.

Reserved internal IP в подсети `a`: Traefik `elastic` `10.0.1.33`, Traefik `app` `10.0.1.34`, `vminsert` `10.0.1.35`. Публичные IP: внешний NLB Traefik `app` и `elastic`.

## Публичный доступ

Браузер → внешний NLB Traefik → entrypoint `public` → Ingress. `app`: Grafana, `grafana.<IP>.sslip.io`. `elastic`: Kibana, `kibana.<IP>.sslip.io`. Elasticsearch снаружи не публикуется: его Ingress на entrypoint `web` внутреннего NLB.

## Traefik

Chart **43.3.0**, 3 реплики. На каждом кластере два Service: internal NLB (`web`) и внешний NLB (`public`). Кластер `elastic`: `traefik-elastic-values.yaml`. Кластер `app`: `traefik-app-values.yaml`.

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

7. **VictoriaMetrics** — см. [monitoring.md](monitoring.md#установка-victoriametrics): сначала namespace `vmks` и `./scripts/apply-cnpg.sh` в `app`, затем `helm`, затем internal NLB `vminsert`.
8. **ECK 3.6.0** в `elastic`: оператор, затем манифесты ECK и Kibana. `apply-eck.sh` можно применять повторно — при неизменных `nodeSets` это no-op.

   ```bash
   helm --kube-context elastic upgrade --install elastic-operator elastic/eck-operator \
     --namespace elastic-system --create-namespace --version 3.6.0 --set replicaCount=3
   ./scripts/apply-eck.sh
   ```

9. **prometheus-elasticsearch-exporter 8.3.0** — см. [monitoring.md](monitoring.md#установка-prometheus-elasticsearch-exporter).
10. **goldpinger 1.2.0** в оба контекста (образ `bloomberg/goldpinger:3.11.5`), затем `manifests/exporter/cilium-scrape.yaml` в оба контекста — три `VMServiceScrape`: `cilium-agent`, `cilium-operator`, `cilium-hubble`. `ServiceMonitor` goldpinger включён в values.

    ```bash
    helm --kube-context app upgrade --install goldpinger goldpinger/goldpinger \
      --namespace goldpinger --create-namespace \
      --version 1.2.0 -f helm/goldpinger-values.yaml
    helm --kube-context elastic upgrade --install goldpinger goldpinger/goldpinger \
      --namespace goldpinger --create-namespace \
      --version 1.2.0 -f helm/goldpinger-values.yaml
    kubectl --context app apply -f manifests/exporter/cilium-scrape.yaml
    kubectl --context elastic apply -f manifests/exporter/cilium-scrape.yaml
    ```

11. **loadgen** в `app`: образ `ghcr.io/patsevanton/elastic-chaos-monkey-mixed`, тег в `loadgen/chart/values.yaml`, собирается workflow `.github/workflows/docker.yml`.

    ```bash
    helm --kube-context app upgrade --install loadgen loadgen/chart \
      --namespace load --create-namespace
    ```

    Ресурс `Namespace` в чарт не входит: helm сам создаёт namespace по `--create-namespace`. Если объявить `Namespace` в шаблоне, установка с `--create-namespace` падает с `namespaces "load" already exists`, а без него — с `namespaces "load" not found`.

## Проверка после установки

- Поды обоих кластеров: нет вне `Running`/`Completed`.
- ES: `kubectl --context elastic -n elastic get elasticsearch elastic` — `HEALTH green`, 9 нод; Kibana — green.
- Индекс: `kubectl --context elastic -n elastic exec elastic-es-master-a-0 -- curl -s 'localhost:9200/load/_settings?pretty'` — 1 primary / 2 replica.
- loadgen: 60/60 Ready; логи `kubectl --context app -n load logs -l app=loadgen` — без `ensureIndex: … retry`.
- vmks в `app`: у подов grafana, vmstorage, vmselect, vminsert, vmagent, kube-state-metrics, node-exporter и оператора задан `priorityClassName: vmks-critical`.
- Коннект до публичных IP из `terraform -chdir=terraform output public_ips_csv`: внешние NLB отвечают (404 на корне — норма), API master — `https://<ip>:443/healthz` = 200; Ingress kibana/grafana — 302.

## Удаление

Порядок удаления релизов, namespace, PVC и облачных ресурсов — в [uninstall.md](uninstall.md).
