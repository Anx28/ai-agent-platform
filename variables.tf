variable "hcloud_token" {
  description = "API-токен проекта Hetzner Cloud (Read & Write). Из TF_VAR_hcloud_token"
  type        = string
  sensitive   = true
}

variable "admin_ip" {
  description = "Публичный адрес с маской для firewall. Из TF_VAR_admin_ip. Узнать: curl -s ifconfig.me"
  type        = string

  validation {
    condition     = can(cidrhost(var.admin_ip, 0))
    error_message = "admin_ip должен быть в формате CIDR, например 203.0.113.10/32."
  }
}

# ВОЛАТИЛЬНО: наличие типов меняется за сутки. up.sh проверяет его по API
# до plan, а precondition в main.tf проверяет ещё раз на этапе plan.
variable "server_type" {
  description = "Тип для postgres, n8n, wikijs"
  type        = string
  default     = "cx23"
}

variable "ollama_server_type" {
  description = "Тип для ollama. null = как server_type. Под модели 7-8B нужно 8 ГБ"
  type        = string
  default     = null
}

# Фактическая локация лабы на 20.10.2026: hel1 (первый запуск попал в fsn1,
# пересоздание перенесло ВМ в hel1, где cx23 в тот момент нашёлся).
# Смена локации пересоздаёт ВСЕ серверы, поэтому при ручном plan/apply
# без TF_VAR_location подставится именно она. up.sh и plan.sh определяют её по API.
variable "location" {
  description = "Локация. Все четыре ВМ в одной. nbg1, fsn1, hel1 живут в eu-central"
  type        = string
  default     = "hel1"
}

variable "image" {
  description = "Образ ОС"
  type        = string
  default     = "ubuntu-24.04"
}

variable "network_cidr" {
  description = "Диапазон приватной сети."
  type        = string
  default     = "10.20.0.0/16"
}

variable "subnet_cidr" {
  description = "Подсеть, из которой раздаются адреса ВМ"
  type        = string
  default     = "10.20.1.0/24"
}

variable "ssh_public_key_path" {
  description = "Публичный ключ ЛАБЫ. Отдельный от основного: Hetzner не принимает один ключ дважды"
  type        = string
  default     = "~/.ssh/light_ed25519.pub"
}
