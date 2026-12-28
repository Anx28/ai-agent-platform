#!/usr/bin/env bash
# Импорт workflow в n8n и прогон его временной проверочной копии.
#
#     ./n8n-flow.sh agent
#
# Берёт n8n/<имя>-workflow.json и n8n/<имя>-check.json. Credential Ollama уже должен быть
# (bash/n8n-chat.sh). Повторный запуск ПЕРЕЗАПИСЫВАЕТ workflow из файла (правки в UI пропадут).
# Проверочная копия начинается с ручного триггера, в узле AI Agent обрабатывает все вопросы и удаляется.
set -euo pipefail
cd "$(dirname "$0")"

NAME="${1:?укажи имя, например light7}"
WF="n8n/$NAME-workflow.json"
CHECK="n8n/$NAME-check.json"
[ -s "$WF" ] && [ -s "$CHECK" ] || { echo "нет $WF или $CHECK"; exit 1; }
CHECK_ID=$(jq -r '.[0].id' "$CHECK")
case "$CHECK_ID" in *[!A-Za-z0-9]* | "") echo "плохой id проверочного workflow"; exit 1 ;; esac

J=.run/vms.json
[ -s "$J" ] || { echo "нет $J - сначала ./up.sh"; exit 1; }
KEY=~/.ssh/light_ed25519
KH=~/.ssh/known_hosts_light
SSH=(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KH" -o ConnectTimeout=8 -o BatchMode=yes)
IP=$(jq -r '.n8n.public_ip' "$J")
PG_PUB=$(jq -r '.postgres.public_ip' "$J")

"${SSH[@]}" root@"$IP" "cat > /opt/n8n/flow-workflow.json" <"$WF"
"${SSH[@]}" root@"$IP" "cat > /opt/n8n/flow-check.json" <"$CHECK"

"${SSH[@]}" root@"$IP" bash -s -- "$CHECK_ID" <<'REMOTE'
set -euo pipefail
cd /opt/n8n
for f in flow-workflow.json flow-check.json; do
  docker compose exec -T n8n-web sh -c "cat > /tmp/$f" <"$f"
done
cli() { docker compose exec -T -e N8N_RUNNERS_BROKER_PORT=5690 n8n-web n8n "$@" </dev/null; }

echo "== Импорт"
cli import:workflow --input=/tmp/flow-workflow.json 2>&1 | grep -i -E 'imported|error' || true
cli import:workflow --input=/tmp/flow-check.json 2>&1 | grep -i -E 'imported|error' || true

echo "== Прогон проверочной копии"
out=$(cli execute --id="$1" 2>&1) || { echo "$out" | tail -30; exit 1; }
echo "$out" | sed -n '/^{/,$p' | jq -r '
  .data.resultData as $r
  | (($r.runData["Split Out"][0].data.main[0]) // []) as $q
  | (($r.runData["AI Agent"][0].data.main[0]) // []) as $a
  | (range(0; ($q | length)) as $i
      | "В: \($q[$i].json.chatInput)\nО: \($a[$i].json.output // "НЕТ ОТВЕТА" | gsub("\\s+"; " "))\n"),
    "вопросов: \($q | length), ответов: \([$a[] | select((.json.output // "") != "")] | length)",
    "время узла агента, с: \((($r.runData["AI Agent"][0].executionTime // 0) / 1000))",
    (if $r.error then "ОШИБКА: " + $r.error.message else empty end)'
REMOTE

echo "== Убираю временный workflow"
"${SSH[@]}" root@"$PG_PUB" 'runuser -u postgres -- psql -d n8n -qtAX -v ON_ERROR_STOP=1' <<SQL
DELETE FROM workflow_entity WHERE id = '$CHECK_ID';
SELECT 'workflow в базе: ' || string_agg(name, ' | ' ORDER BY name) FROM workflow_entity;
SQL
