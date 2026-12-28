# Правила

Перед задачей в соответствующей области открой файл из `docs/agents/` (они не загружаются автоматически):
- изоляция зоны, методы `sg`/`nlb-disable`, state и аннотации — [docs/agents/zone-isolation.md](docs/agents/zone-isolation.md);
- отчёт о прогоне, `effect_metrics`, `dashboard_panel`, «Вывод»/«Ключевые находки» — [docs/agents/chaos-report.md](docs/agents/chaos-report.md);
- установка, `terraform apply`, `apply-eck.sh`, `apply-cnpg.sh`, loadgen, проверка манифестов — [docs/agents/deploy.md](docs/agents/deploy.md);
- диски/квоты, размещение, Grafana/PostgreSQL, Prometheus CRD — [docs/agents/infrastructure.md](docs/agents/infrastructure.md).

- Зона только `ru-central1-a`: изоляция (`scripts/isolate-zone.sh`/`scripts/restore-zone.sh`) и прогон (`scripts/chaos-run.sh`) выполняются исключительно для неё, скрипты отказываются работать с `d`/`f`. Методы, state и аннотации — в [docs/agents/zone-isolation.md](docs/agents/zone-isolation.md).
- Зону ломать только `./scripts/isolate-zone.sh`, чинить только `./scripts/restore-zone.sh`. Power-off VM (`yc compute instance stop`) — не наш сценарий.
- Единственный класс методов сбоя — изоляция зоны (`--method sg` или `--method nlb-disable`) через `isolate-zone.sh`/`restore-zone.sh`; других манифестов хаоса в репозитории нет.
- `terraform apply` для переключения изоляции не применять: SG переключается CLI, иначе apply «чинит» эксперимент. Контракт — в [INFRASTRUCTURE.md](INFRASTRUCTURE.md).
- `terraform apply` идемпотентен и запускается всегда; `./scripts/apply-eck.sh` и `./scripts/apply-cnpg.sh` можно применять повторно. Условия пересоздания нод/PVC и порядок установки — в [docs/agents/deploy.md](docs/agents/deploy.md).
- После прогона хаоса — отчёт о влиянии аннотаций в `docs/chaos-report-<дата>.md`: `RUN_FROM=<epoch начала прогона> ZONES=ru-central1-a ./scripts/collect-chaos-report.sh`. Контракт отчёта, `effect_metrics` и правила для «Вывода»/«Ключевых находок» — в [docs/agents/chaos-report.md](docs/agents/chaos-report.md).
- После старта подов loadgen обязательно проверить логи (`kubectl --context app -n load logs -l app=loadgen`) и не игнорировать регулярные `ensureIndex: … retry`; детали — в [docs/agents/deploy.md](docs/agents/deploy.md).
- Манифесты проверяются без кластера: `./scripts/validate-manifests.sh` — тот же набор, что CI. Детали — в [docs/agents/deploy.md](docs/agents/deploy.md).
- Диски и квоты, размещение стенда, Grafana/PostgreSQL и Prometheus CRD — в [docs/agents/infrastructure.md](docs/agents/infrastructure.md); установка стенда с нуля — в [INFRASTRUCTURE.md](INFRASTRUCTURE.md).
