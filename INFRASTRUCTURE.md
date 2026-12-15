# Развёртывание инфраструктуры: Terraform

Два Yandex Managed Kubernetes 1.35 в одной VPC. `elastic`: шесть node group, master 2 vCPU / 4 ГБ (по одной ноде в зоне) и data 4 vCPU / 16 ГБ (по две ноды в зоне) в `ru-central1-a`/`d`/`e`. `app`: три node group 4 vCPU / 16 ГБ, по одной в тех же зонах. Ноды preemptible, без публичного IP. Загрузочные диски — HDD, кроме зоны `e`: квота `compute.hddDisks.size.ru-central1-e` — 20 ГиБ на всю зону, поэтому ноды зоны `e` на SSD с загрузочным диском 32 ГиБ, PVC Elasticsearch в `e` — `yc-network-ssd`, PVC vmstorage — `yc-network-ssd` во всех зонах (30 ГиБ HDD не влезает в квоту `e`). Исключение: API master обоих кластеров — внешний endpoint (`public_ip = true` в `terraform/k8s.tf`/`terraform/k8s-app.tf`), осознанное решение для доступа с ноутбука. Egress приватных подсетей — один NAT Gateway. Публичные IP только у внешних NLB Traefik. Между кластерами — internal NLB Traefik.

Service account: `elastic-chaos-monkey`.

## Сеть

Подсети `10.0.1.0/24` (`a`), `10.0.2.0/24` (`e`), `10.0.3.0/24` (`d`) общие.

Reserved internal IP в подсети `a`: Traefik `elastic` `10.0.1.33`, Traefik `app` `10.0.1.34`, `vminsert` `10.0.1.35`. Публичные IP: внешний NLB Traefik `app` и `elastic`.

## Публичный доступ

Браузер → внешний NLB Traefik → entrypoint `public` → Ingress. `app`: Grafana, `grafana.<IP>.sslip.io`. `elastic`: Kibana, `kibana.<IP>.sslip.io`. Elasticsearch снаружи не публикуется: его Ingress на entrypoint `web` внутреннего NLB.

## Traefik

Chart **43.3.0**, 3 реплики. На каждом кластере два Service: internal NLB (`web`) и внешний NLB (`public`). Кластер `elastic`: `traefik-elastic-values.yaml`. Кластер `app`: `traefik-app-values.yaml`.

## VictoriaMetrics

Оба кластера, namespace `vmks`, chart **0.100.2**. `app`: Grafana 1 реплика, снаружи через публичный NLB Traefik, VMCluster RF=3, vmstorage 30 ГиБ (SSD). `elastic`: тот же chart без Grafana — CRD оператора для `VMAgent`. Control-plane scrape и recording-правила выключены в обоих. `vminsert` публикуется Service `vminsert-nlb` на `10.0.1.35:8480`. vmagent кластера `elastic` пишет туда remote write, не в vmagent `app`.

Стандартные Prometheus CRD (`monitoring.coreos.com/v1`) ставит чарт `prometheus-community/prometheus-operator-crds` **33.0.2** в оба кластера (namespace `monitoring`) — до чартов, которые рендерят `ServiceMonitor` (Traefik, goldpinger, prometheus-elasticsearch-exporter). Сам prometheus-operator не ставится: `ServiceMonitor` собирает конвертер VM-оператора. Метрики Elasticsearch отдаёт helm-чарт `prometheus-community/prometheus-elasticsearch-exporter` **8.3.0** в кластере `elastic` (3 реплики, `serviceMonitor.enabled: true`).

## Изоляция зоны

Пустой SG `zone-isolation` и четыре NLB стенда. `lifecycle.ignore_changes` на `security_group_ids` у всех девяти node group. Переключение только `./scripts/isolate-zone.sh` / `./scripts/restore-zone.sh`. State: `.state/zone-isolate.env` (`METHOD`, SG или id NLB).

Два метода:

- `--method sg` (по умолчанию) — `isolate-zone.sh` ставит пустой SG `zone-isolation` на `elastic-master-*`, `elastic-data-*` и `app-*` этой зоны. VM остаётся `RUNNING`, зона остаётся в балансировщиках, а трафик из неё снимает health-check NLB по нодам. `restore-zone.sh` возвращает сохранённые SG. `yc managed-kubernetes node-group update` меняет security group на живой VM, не пересоздавая узел (hot-replace), поэтому отдельно проверять пересоздание не нужно. Применение SG к трём node group зоны идёт параллельно: три `yc node-group update` в фоне, скрипты ждут все три.
- `--method nlb-disable` — `isolate-zone.sh` ищет id четырёх NLB по `listeners[].address` (`Traefik elastic` 10.0.1.33, `vminsert` 10.0.1.35, `Traefik app` 10.0.1.34, внешний `Traefik app`) и параллельно вызывает `yc load-balancer network-load-balancer disable-zones` с `--duration`, равным `--nlb-hold` (по умолчанию 180 с, округляется вверх до минут). Узлы и поды не меняются: отказ только в доставке трафика через NLB, ноды остаются `Ready`. `restore-zone.sh` параллельно вызывает `enable-zones` для всех id из state; перед вызовом проверяет `disable_zone_statuses` — зона могла вернуться сама по `--duration`, это не сбой восстановления; no-op `enable-zones` на уже включённой зоне тоже не роняет restore.

При ошибке или Ctrl-C на любом шаге `isolate-zone.sh` сам вызывает `restore-zone.sh` и откатывает зону (state сохраняется, только если откат не удался). Правило «не чаще раза в 2 минуты» действует на один NLB; вызовы для разных NLB идут параллельно.

## Grafana и CloudNativePG

Grafana на кластере `app` — 3 реплики с `required` podAntiAffinity по `topology.kubernetes.io/zone` (жёстко по одной на зону `a`/`d`/`e`): гибель ноды зоны оставляет под Grafana `Pending` до восстановления ноды. Состояние (аннотации, пользователи, сессии) вынесено из SQLite в общий PostgreSQL — PVC у Grafana нет.

PostgreSQL: CloudNativePG, оператор chart **0.30.0** (оператор 1.31.0) в namespace `cnpg-system`, 2 реплики с anti-affinity по зонам. Кластер `pg-grafana` в namespace `vmks`: 3 инстанса PG **17.5-22**, `topologyKey` по зоне, PVC 10 ГиБ `yc-network-hdd` (10 ГиБ влезает в квоту HDD зоны `e`), образ `ghcr.io/cloudnative-pg/postgresql:17.5-22-bookworm`. Синхронная репликация `method: any`, `number: 1`, `dataDurability: preferred`. Без бэкапов. Границу кластера не расширяет, в chaos-сценарии не входит.

Подключение Grafana: `pg-grafana-rw.vmks.svc.cluster.local:5432`, БД `grafana`, пользователь `app`, пароль из секрета `pg-grafana-app`. Установка — `./scripts/apply-cnpg.sh` (идемпотентно).

## Аннотации Grafana

Изоляция отмечается аннотациями в Grafana (`scripts/annotate-grafana.sh`, `POST /api/annotations`, basic-auth `admin` + secret `vmks-grafana`). `isolate-zone.sh`/`restore-zone.sh` ставят пару start/end на каждую изменяемую node group (тег `sg`) или каждый NLB (тег `nlb`). Теги события: `sg`/`nlb`, `isolate`, зона, scope (node group или id NLB), `start`/`end`. `collect-chaos-report.sh` различает kind `sg` и `nlb` в `windows.tsv`, `make-chaos-report.sh` выводит их отдельными разделами с одинаковым набором `effect_metrics`. Дашборды (`cilium-node-latency`, `elasticsearch-cluster`, `elastic-loadgen-app`, `goldpinger`) показывают их слоем «Chaos» (фильтр по тегам `chaos`, `sg`, `nlb`; новые аннотации — `sg` или `nlb`, старые `chaos` остаются в истории). Недоступен Grafana API — прогон прерывается. Аннотации хранятся в PostgreSQL, поэтому переживают пересоздание подов Grafana.

## Требования

- yc CLI, Terraform >= 1.3, kubectl, Helm >= 3, `jq`, `curl`, `envsubst`

## Запуск

Конфигурация Terraform лежит в `terraform/`, поэтому команды запускаются с `-chdir=terraform` из корня репозитория. Сгенерированные из `*.yaml.tftpl` values-файлы (`vmks-values.yaml`, `traefik-elastic-values.yaml`, …) пишутся в корень репозитория: оттуда их читают helm-команды.

```bash
export TF_VAR_folder_id=<folder id>
terraform -chdir=terraform init
terraform -chdir=terraform apply
eval "$(terraform -chdir=terraform output -raw elastic_credentials_command)"
eval "$(terraform -chdir=terraform output -raw app_credentials_command)"
```

Мастер Managed K8s обновляется только на один минор за раз, поэтому переход 1.33 → 1.35 — это два `terraform apply`: сначала `version` в `terraform/k8s.tf`/`terraform/k8s-app.tf` меняется на `1.34` (мастер и node group), затем на `1.35`. Группа узлов не может быть новее мастера. Стенд одноразовый: если промежуточная версия уже закрыта в канале `STABLE`, быстрее пересоздать кластеры.
