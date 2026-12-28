#!/usr/bin/env bash
# Переживают ли воркфлоу и креды пересоздание контейнера ВМЕСТЕ с томом.
# Тогда доказано, что они лежат в PostgreSQL, а расшифровываются ключом из pass.
#
#     ./n8n-check.sh
#
# ВНИМАНИЕ: удаляет том n8n_data (бинарные данные исполнений пропадут).
set -euo pipefail
cd "$(dirname "$0")"

J=.run/vms.json
[ -s "$J" ] || { echo "нет $J - сначала ./up.sh"; exit 1; }
KEY=~/.ssh/light_ed25519
KH=~/.ssh/known_hosts_light
SSH=(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KH" -o ConnectTimeout=8 -o BatchMode=yes)
IP=$(jq -r '.n8n.public_ip' "$J")
PG_PUB=$(jq -r '.postgres.public_ip' "$J")

# Скрипт уходит в bash -s через stdin, поэтому каждому docker compose exec нужен свой stdin,
# иначе он съест остаток скрипта.
"${SSH[@]}" root@"$IP" bash -s <<'REMOTE'
set -euo pipefail
cd /opt/n8n
put() { docker compose exec -T n8n-web sh -c "cat > $1"; }
n8n_cli() { docker compose exec -T n8n-web n8n "$@" </dev/null; }

echo "== 1. Тестовые воркфлоу и креды через CLI (значения фиктивные)"
put /tmp/wf.json <<'JSON'
[{"id":"persistCheck0001","name":"persist-check","nodes":[],"connections":{},"active":false,"settings":{}}]
JSON
put /tmp/cred.json <<'JSON'
[{"id":"persistCred00001","name":"persist-check","type":"httpHeaderAuth","data":{"name":"X-Check","value":"persist-ok"}}]
JSON
n8n_cli import:workflow --input=/tmp/wf.json
n8n_cli import:credentials --input=/tmp/cred.json

echo "== 2. Пересоздание: docker compose down -v, затем up"
docker compose down -v </dev/null
docker compose up -d --wait --wait-timeout 240 </dev/null

echo "== 3. Что осталось после пересоздания"
n8n_cli list:workflow | grep persistCheck0001
if n8n_cli export:credentials --id=persistCred00001 --decrypted | grep -q 'persist-ok'; then
  echo "креды расшифрованы: ДА"
else
  echo "креды расшифрованы: НЕТ"
  exit 1
fi
REMOTE

echo "== 4. Убираю тестовые записи из базы"
"${SSH[@]}" root@"$PG_PUB" 'runuser -u postgres -- psql -d n8n -qtAX -v ON_ERROR_STOP=1' <<'SQL'
DELETE FROM workflow_entity WHERE id = 'persistCheck0001';
DELETE FROM credentials_entity WHERE id = 'persistCred00001';
SELECT 'осталось тестовых записей: ' || ((SELECT count(*) FROM workflow_entity WHERE name = 'persist-check') + (SELECT count(*) FROM credentials_entity WHERE name = 'persist-check'));
SQL
