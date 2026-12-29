#!/usr/bin/env bash
# Проверка YAML стенда без кластера: kubeconform по manifests/ и по рендеру
# loadgen/chart, yamllint по тем же файлам. Нужны helm, kubeconform, yamllint и
# сеть: схемы Kubernetes и CRD скачиваются при каждом прогоне.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

KUBERNETES_VERSION="${KUBERNETES_VERSION:-1.35.0}"
# Схем для CRD нет в kubernetes-json-schema, их публикует datreeio/CRDs-catalog.
CRD_SCHEMA_URL="https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"

for bin in helm kubeconform yamllint; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "нет $bin в PATH" >&2
    exit 1
  fi
done

KC=(kubeconform -strict -summary
  -kubernetes-version "$KUBERNETES_VERSION"
  -skip CustomResourceDefinition
  -schema-location default
  -schema-location "$CRD_SCHEMA_URL")

# Утилита проверки: $1 — метка, остальное — аргументы kubeconform (каталог или
# `-` для stdin). Ресурс без схемы уходит в skipped — это нормально. Красное —
# это invalid или errors больше нуля, а также ноль проверенных ресурсов: так
# выглядит прогон, в котором не скачались схемы.
validate() {
  local label="$1" out valid invalid errors
  shift
  out="$("${KC[@]}" "$@" 2>&1)" || true
  read -r valid invalid errors < <(
    sed -n 's/.*Valid: \([0-9]*\), Invalid: \([0-9]*\), Errors: \([0-9]*\).*/\1 \2 \3/p' <<<"$out" | tail -1
  )
  if [ -z "${valid:-}" ] || [ -z "${invalid:-}" ] || [ -z "${errors:-}" ]; then
    echo "kubeconform $label: нет сводки, проверка не выполнилась:" >&2
    printf '%s\n' "$out" >&2
    exit 1
  fi
  echo "kubeconform $label: valid=$valid invalid=$invalid errors=$errors"
  if [ "$valid" -eq 0 ] || [ "$invalid" -ne 0 ] || [ "$errors" -ne 0 ]; then
    printf '%s\n' "$out" >&2
    exit 1
  fi
}

validate "manifests/" manifests/
if ! RENDERED="$(helm template loadgen loadgen/chart -n load)"; then
  echo "helm template loadgen/chart упал" >&2
  exit 1
fi
validate "loadgen/chart (helm template)" - <<<"$RENDERED"

# Шаблон loadgen/chart/templates/deploy.yaml — Go-шаблон, а не YAML: yamllint на
# нём даёт syntax error. Шаблон проверяется рендером через kubeconform выше, а
# yamllint смотрит Chart.yaml и values.yaml.
echo "yamllint: manifests/, helm/*.yaml, loadgen/chart"
yamllint -f parsable -c .yamllint manifests loadgen/chart/Chart.yaml loadgen/chart/values.yaml helm/*.yaml
