# Удаление стенда

Если зона `ru-central1-a` сейчас изолирована, сначала верните её:

```bash
./scripts/restore-zone.sh
```

Удаление релизов, манифестов и namespace в обоих кластерах:

```bash
# Кластер app
helm --kube-context app uninstall loadgen -n load 2>/dev/null
kubectl --context app delete -f manifests/exporter/cilium-scrape.yaml --ignore-not-found
helm --kube-context app uninstall goldpinger -n goldpinger 2>/dev/null
kubectl --context app delete -f manifests/vminsert/nlb.yaml --ignore-not-found
helm --kube-context app uninstall vmks -n vmks 2>/dev/null
kubectl --context app delete -f manifests/cnpg/cluster.yaml --ignore-not-found
helm --kube-context app uninstall cnpg -n cnpg-system 2>/dev/null
helm --kube-context app uninstall traefik -n traefik 2>/dev/null
helm --kube-context app uninstall prometheus-operator-crds -n monitoring 2>/dev/null
kubectl --context app delete namespace load goldpinger vmks cnpg-system traefik monitoring --ignore-not-found
kubectl --context app delete priorityclass vmks-critical --ignore-not-found
kubectl --context app delete clusterrolebinding loadgen-node-reader --ignore-not-found
kubectl --context app delete clusterrole loadgen-node-reader --ignore-not-found

# Кластер elastic
kubectl --context elastic delete -f manifests/ingress/kibana.yaml -f manifests/ingress/elasticsearch.yaml --ignore-not-found
kubectl --context elastic delete -f manifests/eck/kibana.yaml -f manifests/eck/elasticsearch.yaml --ignore-not-found
helm --kube-context elastic uninstall elasticsearch-exporter -n elastic 2>/dev/null
kubectl --context elastic delete -f manifests/exporter/cilium-scrape.yaml --ignore-not-found
helm --kube-context elastic uninstall goldpinger -n goldpinger 2>/dev/null
helm --kube-context elastic uninstall vmks -n vmks 2>/dev/null
helm --kube-context elastic uninstall elastic-operator -n elastic-system 2>/dev/null
helm --kube-context elastic uninstall traefik -n traefik 2>/dev/null
helm --kube-context elastic uninstall prometheus-operator-crds -n monitoring 2>/dev/null
kubectl --context elastic delete namespace elastic elastic-system goldpinger vmks traefik monitoring --ignore-not-found
kubectl --context elastic delete priorityclass high --ignore-not-found
```

Удаление облачной инфраструктуры:

```bash
terraform -chdir=terraform destroy
```

Перед `terraform destroy` проверьте, что в обоих кластерах не осталось PV и облачных дисков от StatefulSet (Elasticsearch master/data, `vmstorage`, `vmselect`, CNPG `pg-grafana`):

```bash
kubectl --context app get pv
kubectl --context elastic get pv
yc compute disk list
```

PVC от `volumeClaimTemplates` переживают `helm uninstall` и удаление CR `Elasticsearch`; у CNPG (`pg-grafana`) PVC пропадают при удалении CR `Cluster` (storageClass `Delete`). Удаление namespace (`elastic`, `vmks`) снимает оставшиеся PVC и связанные с ними диски CSI, иначе `terraform destroy` может не удалить сеть и кластеры.

CRD оператора VictoriaMetrics (`crds/` чарта) и `elastic-operator` при `helm uninstall` остаются в кластере — при `terraform destroy` они уходят вместе с кластерами, отдельные команды не нужны.

После `terraform destroy` проверьте `yc compute disk list`: лишних дисков от PV быть не должно. Security group по умолчанию (`default-sg-<network_id>`) вручную не удаляется и уходит вместе с VPC.
