# Изоляция зоны `ru-central1-a`

![Изоляция зоны ru-central1-a: два метода](zone-isolation.svg)

## Механизм и state

Пустой SG `zone-isolation` и четыре NLB стенда. `lifecycle.ignore_changes` на `security_group_ids` у всех девяти node group. Переключение только `./scripts/isolate-zone.sh` / `./scripts/restore-zone.sh`. State: `.state/zone-isolate.env` (`METHOD`, SG или id NLB, id серверных операций). Журнал вызовов `yc` с длительностью, id и статусом операций — `.state/yc-calls.log`.

## Два метода

- `--method sg` (по умолчанию) — `isolate-zone.sh` ставит пустой SG `zone-isolation` на `elastic-master-*`, `elastic-data-*` и `app-*` этой зоны. VM остаётся `RUNNING`, зона остаётся в балансировщиках, а трафик из неё снимает health-check NLB по нодам. `restore-zone.sh` возвращает сохранённые SG. `yc managed-kubernetes node-group update` меняет security group на живой VM, не пересоздавая узел (hot-replace), поэтому отдельно проверять пересоздание не нужно.

  Обновления запускаются с `--async` на три node group зоны параллельно, на каждый вызов `yc` действует `YC_CALL_TIMEOUT` (60 с), на изоляцию — `ISOLATE_TIMEOUT` (180 с), на восстановление — `RESTORE_TIMEOUT` (180 с), интервал опроса — `YC_POLL_INTERVAL` (5 с). Серверная операция `yc node-group update` при изоляции остаётся pending (`RECONCILING`), пока пустой SG не вернут, поэтому скрипты не ждут её `done=true`: успех определяется по фактическому SG в `node-group get` на всех трёх группах. Восстановление не ждёт старую pending-операцию: новый update прерывает её, после чего проверяется исходный SG. State удаляется только после успешной проверки всех трёх node group; при ошибке он остаётся для ручного отката.

- `--method nlb-disable` — `isolate-zone.sh` ищет id четырёх NLB по `listeners[].address` (`Traefik elastic` 10.0.1.33, `vminsert` 10.0.1.35, `Traefik app` 10.0.1.34, внешний `Traefik app`) и параллельно вызывает `yc load-balancer network-load-balancer disable-zones` с `--duration`, равным `--nlb-hold` (по умолчанию 180 с, округляется вверх до минут). Узлы и поды не меняются: отказ только в доставке трафика через NLB, ноды остаются `Ready`. `restore-zone.sh` параллельно вызывает `enable-zones` для всех id из state; перед вызовом проверяет `disable_zone_statuses` — зона могла вернуться сама по `--duration`, это не сбой восстановления; no-op `enable-zones` на уже включённой зоне тоже не роняет restore.

## Аннотации Grafana

`annotate-grafana.sh` пишет аннотацию через `kubectl port-forward` к готовому поду Grafana в зоне `d` или `f`: при SG-изоляции зоны `a` публичный NLB `app` может отдавать запросы в недоступную зону. Если port-forward не поднялся, скрипт пробует внешний URL Grafana. Ошибка записи аннотации не прерывает изоляцию или восстановление — скрипт предупреждает и продолжает, потому что иначе потерянная аннотация откатывала бы зону. Аннотация `start` фиксирует начало применения SG, `end` — момент подтверждения SG на node group.

## Откат и ограничения

При ошибке или Ctrl-C на любом шаге `isolate-zone.sh` сам вызывает `restore-zone.sh` и откатывает зону (state сохраняется, только если откат не удался). Правило «не чаще раза в 2 минуты» действует на один NLB; вызовы для разных NLB идут параллельно. Таймаут одного вызова `yc` не отменяет серверную операцию: её id и статус остаются в `.state/yc-calls.log`, а `restore-zone.sh` прерывает зависшую операцию новой.

На живом прогоне 2026-12-29 `--method sg` выявил зависание `yc managed-kubernetes node-group update`: пустой SG на три node group применялся, ноды зоны `a` становились `NotReady`, но каждая операция оставалась в `RECONCILING` более 12 минут и `yc` не возвращался. Тогда скрипт ждал `yc` синхронно, и изоляцию пришлось завершать вручную; из-за длительности больше 5 минут поды зоны `a` были вытеснены и пересозданы. Результаты — в [chaos-report-2026-12-29.md](chaos-report-2026-12-29.md).

После исправления штатный SG-прогон 2026-12-31 прошёл сам: `--method sg` завершился с кодом 0, изоляция длилась ~2 минуты 33 секунды, поды и VM зоны `a` не пересоздавались, `restore-zone.sh` вернул зону за ~33 с, кластер стал `green` с 9 узлами и 0 `es_unassigned`. Аннотации isolate закрылись через 17–18 с после применения SG, поэтому содержательный эффект изоляции в отчёте виден в pre-окнах restore. Результаты — в [chaos-report-2026-12-31.md](chaos-report-2026-12-31.md). `--method nlb-disable` штатно прошёл 2026-12-29 за 278 с с авто-возвратом по `--nlb-hold` 180 с.

## Запуск

- Основной режим (пустой SG, окно `STEP_SECONDS=120` по умолчанию):
  `./scripts/chaos-run.sh`
- Лёгкий режим (отключение зоны на четырёх NLB):
  `./scripts/chaos-run.sh --method nlb-disable`
- Ручной откат по state:
  `./scripts/restore-zone.sh`
- Отказ одной роли/узла без изоляции всей зоны (#72): SG только на одной node group —
  `./scripts/isolate-zone.sh ru-central1-a --ng elastic-master-a`,
  `--ng elastic-data-a` или `--ng app-a`; в state пишется `ISOLATE_NGS`, `restore-zone.sh`
  возвращает и проверяет только выбранные группы.
- Отказ одного NLB (#72): `./scripts/isolate-zone.sh ru-central1-a --method nlb-disable --nlb-id <id>`;
  `--nlb-id` должен входить в четыре NLB стенда, в state пишется `ISOLATE_NLB_IDS`.
  Флаги прокидываются через `./scripts/chaos-run.sh --ng ...` и `--nlb-id ...`.
