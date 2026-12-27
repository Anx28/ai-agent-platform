terraform {
  required_version = ">= 1.6"

  required_providers {
    hcloud = {
      source  = "hetznercloud/hcloud"
      version = "~> 1.68"
    }
  }

  # Параметры backend передаются через TF_HTTP_* (см. env.sh),
  # а не хранятся здесь: адрес и PAT не должны попадать в репозиторий.
  backend "http" {}
}

provider "hcloud" {
  token = var.hcloud_token
}
