#!/usr/bin/env bash
# Credential Ollama и workflow "Chat Message -> Ollama Chat Model" (без агента).
#
#     bash/n8n-chat.sh
#
# Нужны: n8n-setup.sh и ollama-setup.sh отработали, владелец в n8n уже создан.
# Повторный запуск ПЕРЕЗАПИСЫВАЕТ credential и workflow из файлов (правки в UI пропадут).
# Ответ проверяется на временной копии с ручным триггером, она удаляется.
set -euo pipefail
cd "$(dirname "$0")/.."

J=.run/vms.json
[ -s "$J" ] || { echo "нет $J - сначала ./up.sh"; exit 1; }
KEY=~/.ssh/light_ed25519
KH=~/.ssh/known_hosts_light
SSH=(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KH" -o ConnectTimeout=8 -o BatchMode=yes)
IP=$(jq -r '.n8n.public_ip' "$J")
PG_PUB=$(jq -r '.postgres.public_ip' "$J")

for f in chat-credential.json chat-workflow.json chat-check.json; do
  "${SSH[@]}" root@"$IP" "cat > /opt/n8n/$f" <"n8n/$f"
done

"${SSH[@]}" root@"$IP" bash -s <<'REMOTE'
set -euo pipefail
cd /opt/n8n
for f in chat-credential.json chat-workflow.json chat-check.json; do
  docker compose exec -T n8n-web sh -c "cat > /tmp/$f" <"$f"
done
cli() { docker compose exec -T -e N8N_RUNNERS_BROKER_PORT=5690 n8n-web n8n "$@" </dev/null; }

echo "== Импорт"
cli import:credentials --input=/tmp/chat-credential.json 2>&1 | grep -i -E 'imported|error' || true
cli import:workflow --input=/tmp/chat-workflow.json 2>&1 | grep -i -E 'imported|error' || true
cli import:workflow --input=/tmp/chat-check.json 2>&1 | grep -i -E 'imported|error' || true

echo "== Прогон: сообщение -> Basic LLM Chain -> Ollama"
out=$(cli execute --id=light6Check00001 2>&1) || { echo "$out" | tail -30; exit 1; }
echo "$out" | sed -n '/^{/,$p' | jq -r '
  .data.resultData as $r
  | "ответ: " + ($r.runData["Basic LLM Chain"][0].data.main[0][0].json.text // "НЕТ ОТВЕТА"),
    "узел модели отработал: " + (if $r.runData["Ollama Chat Model"] then "да" else "нет" end),
    "время цепочки, с: " + (($r.runData["Basic LLM Chain"][0].executionTime / 1000) | tostring),
    (if $r.error then "ОШИБКА: " + $r.error.message else empty end)'
REMOTE

echo "== Убираю временный workflow"
"${SSH[@]}" root@"$PG_PUB" 'runuser -u postgres -- psql -d n8n -qtAX -v ON_ERROR_STOP=1' <<'SQL'
DELETE FROM workflow_entity WHERE id = 'light6Check00001';
SELECT 'workflow в базе: ' || string_agg(name, ' | ' ORDER BY name) FROM workflow_entity;
SELECT 'credential Ollama: ' || count(*) FROM credentials_entity WHERE id = 'lightOllama00001';
SQL
