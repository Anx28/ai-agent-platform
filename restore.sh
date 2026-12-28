#!/usr/bin/env bash
# Восстановить три базы из каталога backup.sh. Только в ПУСТЫЕ базы: после bash/pg-setup.sh или site.yml --tags db
# и до первого запуска n8n и Wiki.js.
#
#     ./restore.sh ~/labs/light-backups/<дата>
set -euo pipefail
DUMPS=$(realpath "${1:?укажи каталог с дампами}")
cd "$(dirname "$0")"

J=.run/vms.json
[ -s "$J" ] || { echo "нет $J - сначала ./up.sh"; exit 1; }
KEY=~/.ssh/light_ed25519
KH=~/.ssh/known_hosts_light
SSH=(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KH" -o ConnectTimeout=8 -o BatchMode=yes)
PG=$(jq -r '.postgres.public_ip' "$J")
q() { "${SSH[@]}" root@"$PG" "runuser -u postgres -- psql -d $1 -qtAX -F ' ' -v ON_ERROR_STOP=1"; }

# Сначала проверить всё, потом менять: ни одна база не трогается, если хоть что-то не так
for db in n8n wikijs agent_memory; do
  [ -s "$DUMPS/$db.dump" ] && [ -f "$DUMPS/$db.counts" ] || { echo "ОШИБКА: нет дампа $db в $DUMPS"; exit 1; }
  n=$(q "$db" <<<"SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public'")
  [ "$n" = 0 ] || { echo "ОШИБКА: база $db не пустая ($n таблиц). Не восстанавливаю."; exit 1; }
done

for db in n8n wikijs agent_memory; do
  "${SSH[@]}" root@"$PG" "runuser -u postgres -- pg_restore -d $db --exit-on-error" <"$DUMPS/$db.dump"
  got=$(
    q "$db" <<'SQL'
SELECT table_name, (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM public.%I', table_name), false, true, '')))[1]::text
FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE' ORDER BY table_name;
SQL
  )
  [ "$got" = "$(cat "$DUMPS/$db.counts")" ] || { echo "ОШИБКА: $db восстановлена, но строки не совпали"; exit 1; }
  echo "$db: восстановлена, строки совпали"
done
