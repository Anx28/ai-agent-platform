# Четыре ВМ в одной приватной сети.
# Пакеты по ролям ставит cloud-init, сервисы - скрипты *-setup.sh.

# --- Доступность типов: что реально можно заказать в нашей локации -----------
data "hcloud_server_types" "all" {}

locals {
  labels = { project = "light" }

  available_types = toset(flatten([
    for st in data.hcloud_server_types.all.server_types : [
      for loc in st.locations : st.name
      if loc.name == var.location && loc.available
    ]
  ]))

  # Ключ карты - идентичность ресурса: hcloud_server.vm["n8n"].
  # Адреса статические, известны до создания машин.
  vms = {
    postgres = { type = var.server_type, ip = cidrhost(var.subnet_cidr, 10) }
    n8n      = { type = var.server_type, ip = cidrhost(var.subnet_cidr, 11) }
    wikijs   = { type = var.server_type, ip = cidrhost(var.subnet_cidr, 12) }
    ollama   = { type = coalesce(var.ollama_server_type, var.server_type), ip = cidrhost(var.subnet_cidr, 13) }
  }
}

# --- Ключ, сеть, firewall ----------------------------------------------------
resource "hcloud_ssh_key" "lab" {
  name       = "light-lab-key"
  public_key = file(pathexpand(var.ssh_public_key_path))
  labels     = local.labels
}

resource "hcloud_network" "lab" {
  name     = "light-net"
  ip_range = var.network_cidr
  labels   = local.labels
}

resource "hcloud_network_subnet" "lab" {
  network_id   = hcloud_network.lab.id
  type         = "cloud"
  network_zone = "eu-central"
  ip_range     = var.subnet_cidr
}

# Фильтрует только входящее ИЗВНЕ. Трафик между ВМ по приватной сети
# правилами не режется. Порты сервисов наружу не открываются:
# доступ к UI - через SSH-туннель.
resource "hcloud_firewall" "lab" {
  name   = "light-fw"
  labels = local.labels

  rule {
    direction  = "in"
    protocol   = "tcp"
    port       = "22"
    source_ips = [var.admin_ip]
  }
}

# --- Четыре разные машины ----------------------------------------------------
resource "hcloud_server" "vm" {
  for_each = local.vms

  name         = "light-${each.key}"
  server_type  = each.value.type
  image        = var.image
  location     = var.location
  ssh_keys     = [hcloud_ssh_key.lab.id]
  firewall_ids = [hcloud_firewall.lab.id]

  user_data = templatefile("${path.module}/cloud-init.yaml.tftpl", {
    name               = each.key
    private_net_script = file("${path.module}/private-net.sh")
  })

  # inline-блок: сеть подключается при создании, а не после
  network {
    network_id = hcloud_network.lab.id
    ip         = each.value.ip
  }

  public_net {
    ipv4_enabled = true # нужен, чтобы тянуть пакеты и образы из интернета
    ipv6_enabled = false
  }

  labels = merge(local.labels, { role = each.key })

  # Сеть должна существовать раньше сервера, который в неё включается
  depends_on = [hcloud_network_subnet.lab]

  lifecycle {
    precondition {
      condition     = contains(local.available_types, each.value.type)
      error_message = "Тип ${each.value.type} сейчас недоступен в ${var.location}. Проверь наличие по API и смени server_type/location."
    }
  }
}
