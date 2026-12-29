# Изоляция зоны `ru-central1-a`

![Изоляция зоны ru-central1-a: два метода](zone-isolation.svg)

## Механизм и state

Пустой SG `zone-isolation` и четыре NLB стенда. `lifecycle.ignore_changes` на `security_group_ids` у всех девяти node group. Переключение только `./scripts/isolate-zone.sh` / `./scripts/restore-zone.sh`. State: `.state/zone-isolate.env` (`METHOD`, SG или id NLB).

## Два метода

- `--method sg` (по умолчанию) — `isolate-zone.sh` ставит пустой SG `zone-isolation` на `elastic-master-*`, `elastic-data-*` и `app-*` этой зоны. VM остаётся `RUNNING`, зона остаётся в балансировщиках, а трафик из неё снимает health-check NLB по нодам. `restore-zone.sh` возвращает сохранённые SG. `yc managed-kubernetes node-group update` меняет security group на живой VM, не пересоздавая узел (hot-replace), поэтому отдельно проверять пересоздание не нужно. Применение SG к трём node group зоны идёт параллельно: три `yc node-group update` в фоне, скрипты ждут все три.
- `--method nlb-disable` — `isolate-zone.sh` ищет id четырёх NLB по `listeners[].address` (`Traefik elastic` 10.0.1.33, `vminsert` 10.0.1.35, `Traefik app` 10.0.1.34, внешний `Traefik app`) и параллельно вызывает `yc load-balancer network-load-balancer disable-zones` с `--duration`, равным `--nlb-hold` (по умолчанию 180 с, округляется вверх до минут). Узлы и поды не меняются: отказ только в доставке трафика через NLB, ноды остаются `Ready`. `restore-zone.sh` параллельно вызывает `enable-zones` для всех id из state; перед вызовом проверяет `disable_zone_statuses` — зона могла вернуться сама по `--duration`, это не сбой восстановления; no-op `enable-zones` на уже включённой зоне тоже не роняет restore.

## Откат и ограничения

При ошибке или Ctrl-C на любом шаге `isolate-zone.sh` сам вызывает `restore-zone.sh` и откатывает зону (state сохраняется, только если откат не удался). Правило «не чаще раза в 2 минуты» действует на один NLB; вызовы для разных NLB идут параллельно.

## Запуск

- Основной режим (пустой SG, окно `STEP_SECONDS=120` по умолчанию):
  `./scripts/chaos-run.sh`
- Лёгкий режим (отключение зоны на четырёх NLB):
  `./scripts/chaos-run.sh --method nlb-disable`
- Ручной откат по state:
  `./scripts/restore-zone.sh`
