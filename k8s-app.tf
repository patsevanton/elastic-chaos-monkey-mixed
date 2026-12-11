resource "yandex_kubernetes_cluster" "app" {
  name       = "app"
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

  # elastic уже занял дефолты 10.112.0.0/16 и 10.96.0.0/16
  cluster_ipv4_range = "10.113.0.0/16"
  service_ipv4_range = "10.97.0.0/16"

  depends_on = [
    time_sleep.wait_sa,
    time_sleep.wait_lb_release,
  ]
}

resource "yandex_kubernetes_node_group" "app_a" {
  name        = "app-a"
  description = "Worker in ru-central1-a"
  cluster_id  = yandex_kubernetes_cluster.app.id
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
    name        = "rc1a-app-{instance.short_id}"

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

resource "yandex_kubernetes_node_group" "app_e" {
  name        = "app-e"
  description = "Worker in ru-central1-e"
  cluster_id  = yandex_kubernetes_cluster.app.id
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
    name        = "rc1e-app-{instance.short_id}"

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

resource "yandex_kubernetes_node_group" "app_d" {
  name        = "app-d"
  description = "Worker in ru-central1-d"
  cluster_id  = yandex_kubernetes_cluster.app.id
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
    name        = "rc1d-app-{instance.short_id}"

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

output "app_credentials_command" {
  value = "yc managed-kubernetes cluster get-credentials --id ${yandex_kubernetes_cluster.app.id} --external --force --context-name app"
}
