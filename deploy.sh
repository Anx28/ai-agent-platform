#!/usr/bin/env bash
# Весь стенд с нуля одной командой.
#
#     ./deploy.sh                               # чистое развёртывание
#     ./deploy.sh ~/labs/light-backups/<дата>   # с восстановлением баз
#
# Нужен разблокированный pass. ВМ должны отсутствовать (сначала ./down.sh destroy).
# ВМ создаёт Terraform, всё на них настраивает Ansible (ansible/site.yml).
set -euo pipefail
DUMPS="${1:-}"
[ -z "$DUMPS" ] || DUMPS=$(realpath "$DUMPS")
cd "$(dirname "$0")"

# Типы: модели 0.8b хватает базового, отдельный крупный под Ollama не берём
export TF_VAR_server_type="${TF_VAR_server_type:-cpx22}"
export OLLAMA_PREF="${OLLAMA_PREF-}"

if [ -n "$DUMPS" ]; then
  for db in n8n wikijs agent_memory; do
    [ -s "$DUMPS/$db.dump" ] || { echo "ОШИБКА: нет $DUMPS/$db.dump"; exit 1; }
  done
fi

start=$(date +%s)
step() { echo; echo "########## $* (+$(($(date +%s) - start)) с)"; }

step "ВМ, сеть, firewall (Terraform + cloud-init)"
./up.sh
step "Готовность и связность"
./verify.sh
play() { (cd ansible && ansible-playbook site.yml "$@"); }

if [ -n "$DUMPS" ]; then
  # restore.sh пишет только в пустые базы: сначала роли и базы, потом данные, потом сервисы
  step "Роли и базы (Ansible)"
  play --tags db
  step "Восстановление баз"
  ./restore.sh "$DUMPS"
fi
step "Сервисы и настройки (Ansible)"
play
step "Доступ к базам по слоям"
./pg-check.sh

if [ -n "$DUMPS" ]; then
  step "Ключ шифрования подходит к восстановленным credentials"
  ip=$(jq -r '.n8n.public_ip' .run/vms.json)
  ssh -i ~/.ssh/light_ed25519 -o UserKnownHostsFile=~/.ssh/known_hosts_light -o BatchMode=yes root@"$ip" \
    'cd /opt/n8n && docker compose exec -T n8n-web n8n export:credentials --id=lightOllama00001 --decrypted </dev/null 2>/dev/null | grep -q "10.20.1.13"' &&
    echo "credential Ollama расшифрован: ДА"
fi
step "Готово"
