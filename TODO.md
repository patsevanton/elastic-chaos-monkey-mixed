# TODO

Открытых задач нет. Скрейпинг `cilium-agent`, `cilium-operator` и `hubble` настроен
(`manifests/exporter/cilium-scrape.yaml`, issue #28), label `cluster` у
`elasticsearch_*` метрик снят на скрейпе — смысл «кластер» остался один,
`cluster_name` (issue #29). Как обновлять CRD оператора VictoriaMetrics —
в [INFRASTRUCTURE.md](INFRASTRUCTURE.md), раздел «Обновление CRD оператора
VictoriaMetrics» (issue #22).
