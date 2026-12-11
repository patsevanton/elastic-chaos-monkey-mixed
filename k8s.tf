resource "yandex_iam_service_account" "elastic_chaos_monkey" {
  folder_id = var.folder_id
  name      = "elastic-chaos-monkey"
}

resource "yandex_resourcemanager_folder_iam_member" "elastic_chaos_monkey_editor" {
  folder_id = var.folder_id
  role      = "editor"
  member    = "serviceAccount:${yandex_iam_service_account.elastic_chaos_monkey.id}"
}

resource "yandex_resourcemanager_folder_iam_member" "elastic_chaos_monkey_tunnel_agent" {
  folder_id = var.folder_id
  role      = "k8s.tunnelClusters.agent"
  member    = "serviceAccount:${yandex_iam_service_account.elastic_chaos_monkey.id}"
}

resource "yandex_resourcemanager_folder_iam_member" "elastic_chaos_monkey_public_admin" {
  folder_id = var.folder_id
  role      = "vpc.publicAdmin"
  member    = "serviceAccount:${yandex_iam_service_account.elastic_chaos_monkey.id}"
}

resource "time_sleep" "wait_sa" {
  create_duration = "20s"
  depends_on = [
    yandex_iam_service_account.elastic_chaos_monkey,
    yandex_resourcemanager_folder_iam_member.elastic_chaos_monkey_editor,
    yandex_resourcemanager_folder_iam_member.elastic_chaos_monkey_tunnel_agent,
    yandex_resourcemanager_folder_iam_member.elastic_chaos_monkey_public_admin,
  ]
}

resource "yandex_kubernetes_cluster" "elastic_chaos" {
  name       = "elastic"
  folder_id  = var.folder_id
  network_id = local.network_id

  master {
    version = "1.33"
    regional {
      region = "ru-central1"

      location {
        zone      = local.subnet_a_zone
        subnet_id = local.subnet_a_id
      }

      location {
        zone      = local.subnet_e_zone
        subnet_id = local.subnet_e_id
      }

      location {
        zone      = local.subnet_d_zone
        subnet_id = local.subnet_d_id
      }
    }

    public_ip = true
  }

  service_account_id      = yandex_iam_service_account.elastic_chaos_monkey.id
  node_service_account_id = yandex_iam_service_account.elastic_chaos_monkey.id
  release_channel         = "STABLE"

  network_implementation {
    cilium {}
  }

  # Зависимость от ожидания применения IAM-ролей.
  # При destroy кластер должен удалиться ДО time_sleep.wait_lb_release,
  # чтобы CCM успел снять internal NLB Traefik (и ES).
  depends_on = [
    time_sleep.wait_sa,
    time_sleep.wait_lb_release,
  ]
}

resource "yandex_kubernetes_node_group" "elastic_master_a" {
  name        = "elastic-master-a"
  description = "Elasticsearch master in ru-central1-a"
  cluster_id  = yandex_kubernetes_cluster.elastic_chaos.id
  version     = "1.33"

  scale_policy {
    fixed_scale {
      size = 1
    }
  }

  allocation_policy {
    location { zone = local.subnet_a_zone }
  }

  instance_template {
    platform_id = "standard-v3"
    name        = "rc1a-elastic-master-{instance.short_id}"

    network_interface {
      nat        = false
      subnet_ids = [local.subnet_a_id]
    }

    resources {
      cores  = 2
      memory = 4
    }

    boot_disk {
      type = "network-hdd"
      size = 64
    }

    scheduling_policy {
      preemptible = true
    }
  }

  lifecycle {
    ignore_changes = [instance_template[0].network_interface[0].security_group_ids]
  }
}

resource "yandex_kubernetes_node_group" "elastic_master_e" {
  name        = "elastic-master-e"
  description = "Elasticsearch master in ru-central1-e"
  cluster_id  = yandex_kubernetes_cluster.elastic_chaos.id
  version     = "1.33"

  scale_policy {
    fixed_scale {
      size = 1
    }
  }

  allocation_policy {
    location { zone = local.subnet_e_zone }
  }

  instance_template {
    platform_id = "standard-v3"
    name        = "rc1e-elastic-master-{instance.short_id}"

    network_interface {
      nat        = false
      subnet_ids = [local.subnet_e_id]
    }

    resources {
      cores  = 2
      memory = 4
    }

    boot_disk {
      # В зоне e квота HDD — 20 ГиБ на всю зону, поэтому загрузочный диск на SSD.
      type = "network-ssd"
      size = 32
    }

    scheduling_policy {
      preemptible = true
    }
  }

  lifecycle {
    ignore_changes = [instance_template[0].network_interface[0].security_group_ids]
  }
}

resource "yandex_kubernetes_node_group" "elastic_master_d" {
  name        = "elastic-master-d"
  description = "Elasticsearch master in ru-central1-d"
  cluster_id  = yandex_kubernetes_cluster.elastic_chaos.id
  version     = "1.33"

  scale_policy {
    fixed_scale {
      size = 1
    }
  }

  allocation_policy {
    location { zone = local.subnet_d_zone }
  }

  instance_template {
    platform_id = "standard-v3"
    name        = "rc1d-elastic-master-{instance.short_id}"

    network_interface {
      nat        = false
      subnet_ids = [local.subnet_d_id]
    }

    resources {
      cores  = 2
      memory = 4
    }

    boot_disk {
      type = "network-hdd"
      size = 64
    }

    scheduling_policy {
      preemptible = true
    }
  }

  lifecycle {
    ignore_changes = [instance_template[0].network_interface[0].security_group_ids]
  }
}

resource "yandex_kubernetes_node_group" "elastic_data_a" {
  name        = "elastic-data-a"
  description = "Elasticsearch data in ru-central1-a"
  cluster_id  = yandex_kubernetes_cluster.elastic_chaos.id
  version     = "1.33"

  scale_policy {
    fixed_scale {
      size = 2
    }
  }

  allocation_policy {
    location { zone = local.subnet_a_zone }
  }

  instance_template {
    platform_id = "standard-v3"
    name        = "rc1a-elastic-data-{instance.short_id}"

    network_interface {
      nat        = false
      subnet_ids = [local.subnet_a_id]
    }

    resources {
      cores  = 4
      memory = 16
    }

    boot_disk {
      type = "network-hdd"
      size = 64
    }

    scheduling_policy {
      preemptible = true
    }
  }

  lifecycle {
    ignore_changes = [instance_template[0].network_interface[0].security_group_ids]
  }
}

resource "yandex_kubernetes_node_group" "elastic_data_e" {
  name        = "elastic-data-e"
  description = "Elasticsearch data in ru-central1-e"
  cluster_id  = yandex_kubernetes_cluster.elastic_chaos.id
  version     = "1.33"

  scale_policy {
    fixed_scale {
      size = 2
    }
  }

  allocation_policy {
    location { zone = local.subnet_e_zone }
  }

  instance_template {
    platform_id = "standard-v3"
    name        = "rc1e-elastic-data-{instance.short_id}"

    network_interface {
      nat        = false
      subnet_ids = [local.subnet_e_id]
    }

    resources {
      cores  = 4
      memory = 16
    }

    boot_disk {
      # В зоне e квота HDD — 20 ГиБ на всю зону, поэтому загрузочный диск на SSD.
      type = "network-ssd"
      size = 32
    }

    scheduling_policy {
      preemptible = true
    }
  }

  lifecycle {
    ignore_changes = [instance_template[0].network_interface[0].security_group_ids]
  }
}

resource "yandex_kubernetes_node_group" "elastic_data_d" {
  name        = "elastic-data-d"
  description = "Elasticsearch data in ru-central1-d"
  cluster_id  = yandex_kubernetes_cluster.elastic_chaos.id
  version     = "1.33"

  scale_policy {
    fixed_scale {
      size = 2
    }
  }

  allocation_policy {
    location { zone = local.subnet_d_zone }
  }

  instance_template {
    platform_id = "standard-v3"
    name        = "rc1d-elastic-data-{instance.short_id}"

    network_interface {
      nat        = false
      subnet_ids = [local.subnet_d_id]
    }

    resources {
      cores  = 4
      memory = 16
    }

    boot_disk {
      type = "network-hdd"
      size = 64
    }

    scheduling_policy {
      preemptible = true
    }
  }

  lifecycle {
    ignore_changes = [instance_template[0].network_interface[0].security_group_ids]
  }
}

output "elastic_credentials_command" {
  value = "yc managed-kubernetes cluster get-credentials --id ${yandex_kubernetes_cluster.elastic_chaos.id} --external --force --context-name elastic"
}

output "nlb_subnet_id" {
  description = "Подсеть a для internal NLB"
  value       = local.subnet_a_id
}

output "zone_isolation_sg_id" {
  description = "ID пустого Security Group для изоляции зоны"
  value       = yandex_vpc_security_group.zone_isolation.id
}

