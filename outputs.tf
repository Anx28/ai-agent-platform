output "vms" {
  description = "имя -> адреса. Это же будущий inventory для Ansible"
  value = {
    for k, s in hcloud_server.vm : k => {
      public_ip  = s.ipv4_address
      private_ip = local.vms[k].ip
      type       = s.server_type
    }
  }
}

output "ssh" {
  description = "Как зайти на каждую ВМ"
  value = {
    for k, s in hcloud_server.vm : k => "ssh -i ~/.ssh/light_ed25519 root@${s.ipv4_address}"
  }
}
