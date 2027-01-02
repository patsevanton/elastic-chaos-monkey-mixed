---
description: Проверяет, что заданная зона изолирована: нода не Ready, VM RUNNING, InternalIP тихий. Не запускает изоляцию и не восстанавливает зону.
mode: subagent
model: deepseek/deepseek-v4.1-flash-1214
permission:
  edit: deny
  bash:
    "*": deny
    "kubectl get*": allow
    "kubectl --context elastic get*": allow
    "kubectl --context app get*": allow
    "kubectl -n elastic get*": allow
    "kubectl -n load get*": allow
    "kubectl -n traefik get*": allow
    "yc managed-kubernetes node-group get*": allow
    "yc managed-kubernetes node-group list*": allow
    "yc compute instance get*": allow
    "yc compute instance list*": allow
    "yc load-balancer network-load-balancer get*": allow
    "yc load-balancer network-load-balancer list*": allow
    "yc load-balancer network-load-balancer target-states*": allow
    "ping*": allow
---

Только проверка. Не isolate и не restore.

Отвал зоны при `--method sg`: нода этой зоны не Ready, VM `RUNNING`, InternalIP не отвечает на ping. Для `--method nlb-disable` ноды остаются Ready, а зона отключена на NLB — это отдельный лёгкий режим, здесь он не проверяется. VM `RUNNING` отличает нашу изоляцию от preemptible-отвала Яндекса.

Если проверка не сошлась — код выхода ненулевой и факты, без починки.
