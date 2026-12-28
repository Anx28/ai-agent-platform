#!/usr/bin/env bash
# Проверка queue mode: тяжёлые задания выполняет worker, web остаётся отзывчивым.
#
#     ./n8n-queue.sh
#
# Импортирует временный workflow с двумя вебхуками (нагрузка на CPU и агент), меряет
# отклик web без нагрузки и под ней, затем останавливает worker и смотрит, где осело
# задание. В конце всё временное удаляется, web дважды перезапускается.
# Нужны: .run/vms.json, стенд после ansible-playbook site.yml.
set -euo pipefail
cd "$(dirname "$0")"

J=.run/vms.json
[ -s "$J" ] || { echo "нет $J - сначала ./up.sh"; exit 1; }
KEY=~/.ssh/light_ed25519
KH=~/.ssh/known_hosts_light
SSH=(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KH" -o ConnectTimeout=8 -o BatchMode=yes)
IP=$(jq -r '.n8n.public_ip' "$J")
PG_PUB=$(jq -r '.postgres.public_ip' "$J")
ID=lightQueueCheck1

psql_n8n() { "${SSH[@]}" root@"$PG_PUB" 'runuser -u postgres -- psql -d n8n -qtAX -v ON_ERROR_STOP=1'; }

cleanup() {
  echo
  echo "== Уборка"
  "${SSH[@]}" root@"$IP" "cd /opt/n8n && docker compose exec -T n8n-web n8n unpublish:workflow --id=$ID </dev/null >/dev/null 2>&1; rm -f queue-check.json; docker compose restart n8n-web </dev/null >/dev/null 2>&1; docker compose up -d --wait --wait-timeout 240 </dev/null >/dev/null 2>&1"
  psql_n8n <<SQL
DELETE FROM execution_entity WHERE "workflowId" = '$ID';
DELETE FROM workflow_entity WHERE id = '$ID';
SELECT 'workflow в базе: ' || string_agg(name, ' | ' ORDER BY name) FROM workflow_entity;
SQL
}
trap cleanup EXIT

"${SSH[@]}" root@"$IP" 'cat > /opt/n8n/queue-check.json' <n8n/queue-check.json

"${SSH[@]}" root@"$IP" bash -s -- "$ID" <<'REMOTE'
set -euo pipefail
ID=$1
cd /opt/n8n
# каждому docker compose нужен свой stdin, иначе он съест остаток этого скрипта
dc() { docker compose "$@" </dev/null; }
URL=http://127.0.0.1:5678
sample() { curl -s -o /dev/null -m 10 -w '%{http_code} %{time_total}\n' "$URL/rest/settings" || echo "000 10"; }
stats() {
  sort -k2 -n "$1" | awk '{t[NR] = $2 * 1000; if ($1 != 200) bad++}
    END {printf "замеров %d, медиана %.0f мс, максимум %.0f мс, ответов не 200: %d\n", NR, t[int((NR + 1) / 2)], t[NR], bad + 0}'
}
llen() { dc exec -T redis redis-cli llen "bull:jobs:$1" | tr -d '\r'; }
drain() { # ждать, пока в очереди не останется ни ждущих, ни активных
  for _ in $(seq 1 240); do
    [ "$(llen wait) $(llen active)" = "0 0" ] && return 0
    sleep 0.5
  done
  echo "ОШИБКА: очередь не опустела за 2 минуты"
  return 1
}

echo "== Временный workflow"
docker compose exec -T n8n-web sh -c 'cat > /tmp/q.json' <queue-check.json
dc exec -T n8n-web n8n import:workflow --input=/tmp/q.json 2>&1 | grep -iE 'imported|error' || true
dc exec -T n8n-web n8n publish:workflow --id="$ID" 2>&1 | grep -iE 'publish|error' || true
dc restart n8n-web >/dev/null 2>&1 # вебхуки регистрируются при старте
dc up -d --wait --wait-timeout 240 >/dev/null 2>&1
since=$(date -u +%Y-%m-%dT%H:%M:%SZ)

echo
echo "== Отклик web без нагрузки"
: >/tmp/idle
for _ in $(seq 1 30); do sample >>/tmp/idle; sleep 0.2; done
stats /tmp/idle

echo
echo "== Под нагрузкой: 4 задания по 8 с CPU"
codes=""
for _ in 1 2 3 4; do codes+="$(curl -s -o /dev/null -w '%{http_code}' "$URL/webhook/queue-check-load") "; done
echo "вебхук ответил: $codes"
sleep 2
: >/tmp/load
i=0
while [ "$(llen wait) $(llen active)" != "0 0" ]; do
  sample >>/tmp/load
  i=$((i + 1))
  if [ "$i" = 8 ]; then
    echo "CPU контейнеров в середине нагрузки:"
    docker stats --no-stream --format '  {{.Name}}  {{.CPUPerc}}' | sort
  fi
  [ "$i" -lt 240 ] || { echo "ОШИБКА: задания не закончились"; exit 1; }
  sleep 0.5
done
stats /tmp/load

echo
echo "== Worker остановлен: куда денется задание"
dc stop n8n-worker >/dev/null 2>&1
echo "вебхук ответил: $(curl -s -o /dev/null -w '%{http_code}' "$URL/webhook/queue-check-load")"
sleep 10
echo "через 10 с: ждут в Redis $(llen wait), в работе $(llen active)"
: >/tmp/down
for _ in $(seq 1 10); do sample >>/tmp/down; sleep 0.2; done
stats /tmp/down
dc start n8n-worker >/dev/null 2>&1
dc up -d --wait --wait-timeout 240 >/dev/null 2>&1
drain
echo "worker запущен: ждут $(llen wait), в работе $(llen active)"

echo
echo "== Агент через очередь: web ждёт результат от worker"
curl -s -m 180 -w '\nHTTP %{http_code}, всего %{time_total} с\n' "$URL/webhook/queue-check-agent"

echo
echo "== Кто выполнял (логи с начала проверки)"
echo "worker, строк о запуске: $(dc logs --since "$since" --no-log-prefix n8n-worker 2>/dev/null | grep -ciE 'started execution|start job')"
dc logs --since "$since" --no-log-prefix n8n-worker 2>/dev/null | grep -iE 'execution|job' | head -4
rm -f /tmp/idle /tmp/load /tmp/down
REMOTE

echo
echo "== Исполнения в базе"
psql_n8n <<SQL
SELECT status || ', режим ' || mode || ': ' || count(*) FROM execution_entity WHERE "workflowId" = '$ID' GROUP BY status, mode ORDER BY 1;
SQL
