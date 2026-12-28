#!/usr/bin/env bash
# Память агента в PostgreSQL (база agent_memory).
# Сценарий: "меня зовут Саня" -> "как меня зовут?" -> перезапуск n8n -> "как меня зовут?"
#
#     ./n8n-memory.sh
#
# Нужны: credential Ollama (site.yml или bash/n8n-chat.sh), разблокированный pass.
# Проверка идёт с отдельным ключом памяти check-light8 и подчищается.
# Повторный запуск ПЕРЕЗАПИСЫВАЕТ credential и workflow из файлов.
set -euo pipefail
cd "$(dirname "$0")"

J=.run/vms.json
[ -s "$J" ] || { echo "нет $J - сначала ./up.sh"; exit 1; }
KEY=~/.ssh/light_ed25519
KH=~/.ssh/known_hosts_light
SSH=(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KH" -o ConnectTimeout=8 -o BatchMode=yes)
IP=$(jq -r '.n8n.public_ip' "$J")
PG_PUB=$(jq -r '.postgres.public_ip' "$J")
PG_PRIV=$(jq -r '.postgres.private_ip' "$J")

echo "== Credential Postgres для памяти (пароль из pass, через stdin)"
pw=$(pass show light/pg/agent_memory)
[ -n "$pw" ] || { echo "ОШИБКА: pass не отдал пароль (разблокирован?)"; exit 1; }
# printf встроенный: пароля нет в argv; временный файл в контейнере удаляется
printf '[{"id":"lightPgMemory001","name":"Postgres (память агента)","type":"postgres","data":{"host":"%s","port":5432,"database":"agent_memory","user":"agent_memory","password":"%s","ssl":"disable"}}]\n' "$PG_PRIV" "$pw" |
  "${SSH[@]}" root@"$IP" 'cd /opt/n8n && docker compose exec -T n8n-web sh -c "umask 077; cat > /tmp/pgcred.json; n8n import:credentials --input=/tmp/pgcred.json >/dev/null 2>&1; rc=\$?; rm -f /tmp/pgcred.json; exit \$rc"'
unset pw
echo "  импортирован"

echo "== Workflow с памятью"
"${SSH[@]}" root@"$IP" 'cd /opt/n8n && docker compose exec -T n8n-web sh -c "cat > /tmp/wf.json" && docker compose exec -T n8n-web n8n import:workflow --input=/tmp/wf.json </dev/null 2>&1 | grep -i -E "imported|error"' <n8n/memory-workflow.json

ask() {
  jq --arg m "$1" '(.[0].nodes[] | select(.name == "Message") | .parameters.assignments.assignments[0].value) = $m' n8n/memory-check.json |
    "${SSH[@]}" root@"$IP" 'cd /opt/n8n && docker compose exec -T n8n-web sh -c "cat > /tmp/check.json" && docker compose exec -T -e N8N_RUNNERS_BROKER_PORT=5690 n8n-web sh -c "n8n import:workflow --input=/tmp/check.json >/dev/null 2>&1 && n8n execute --id=light8Check00001 2>&1" </dev/null' |
    sed -n '/^{/,$p' |
    jq -r '.data.resultData as $r | ($r.runData["AI Agent"][0].data.main[0][0].json.output // ("ОШИБКА: " + ($r.error.message // "нет ответа"))) | gsub("\\s+"; " ")'
}
turn() {
  local a
  a=$(ask "$1")
  printf 'В: %s\nО: %s\n' "$1" "$a"
  LAST=$a
}

echo
echo "== До перезапуска"
turn "Я — Саня."
turn "Как меня зовут?"
before=$LAST

echo
echo "== Перезапуск n8n"
"${SSH[@]}" root@"$IP" 'cd /opt/n8n && docker compose restart n8n-web </dev/null >/dev/null 2>&1 && docker compose up -d --wait --wait-timeout 240 </dev/null >/dev/null 2>&1 && docker compose ps --format "{{.Name}}  {{.Status}}" </dev/null'

echo
echo "== После перезапуска"
turn "Как меня зовут?"
after=$LAST

echo
echo "имя названо до перезапуска: $(grep -qi 'сан' <<<"$before" && echo ДА || echo НЕТ), после: $(grep -qi 'сан' <<<"$after" && echo ДА || echo НЕТ)"

echo
echo "== Что лежит в agent_memory; затем уборка проверочных записей"
"${SSH[@]}" root@"$PG_PUB" 'runuser -u postgres -- psql -d agent_memory -qtAX -v ON_ERROR_STOP=1' <<'SQL'
SELECT 'ключ ' || session_id || ': сообщений ' || count(*) FROM n8n_chat_histories GROUP BY session_id;
DELETE FROM n8n_chat_histories WHERE session_id LIKE '%check-light8%';
SELECT 'после уборки проверочных: ' || count(*) FROM n8n_chat_histories;
SQL
"${SSH[@]}" root@"$PG_PUB" 'runuser -u postgres -- psql -d n8n -qtAX -v ON_ERROR_STOP=1' <<'SQL'
DELETE FROM workflow_entity WHERE id = 'light8Check00001';
SELECT 'workflow в базе: ' || string_agg(name, ' | ' ORDER BY name) FROM workflow_entity;
SQL
