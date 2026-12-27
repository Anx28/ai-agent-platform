#!/usr/bin/env bash
# Дампы трёх баз на этот компьютер и проверка, что они восстанавливаются.
#
#     ./backup.sh         # дамп и проверка на временных базах
#     ./backup.sh stop    # сначала остановить n8n и Wiki.js (последний дамп перед сносом)
#
# В дампах хеши паролей и зашифрованные credentials: каталог вне git, права только владельцу.
set -euo pipefail
cd "$(dirname "$0")"
umask 077

J=.run/vms.json
[ -s "$J" ] || { echo "нет $J - сначала ./up.sh"; exit 1; }
KEY=~/.ssh/light_ed25519
KH=~/.ssh/known_hosts_light
SSH=(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KH" -o ConnectTimeout=8 -o BatchMode=yes)
PG=$(jq -r '.postgres.public_ip' "$J")
OUT="$HOME/labs/light-backups/$(date +%F_%H%M%S)"
mkdir -p "$OUT"

if [ "${1:-}" = stop ]; then
  for pair in n8n:/opt/n8n wikijs:/opt/wiki; do
    ip=$(jq -r --arg n "${pair%%:*}" '.[$n].public_ip' "$J")
    "${SSH[@]}" root@"$ip" "cd ${pair#*:} && docker compose stop </dev/null >/dev/null 2>&1"
    echo "остановлен: ${pair%%:*}"
  done
fi

# точное число строк в каждой таблице базы
counts() {
  "${SSH[@]}" root@"$PG" "runuser -u postgres -- psql -d $1 -qtAX -F ' ' -v ON_ERROR_STOP=1" <<'SQL'
SELECT table_name, (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM public.%I', table_name), false, true, '')))[1]::text
FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE' ORDER BY table_name;
SQL
}
pg() { "${SSH[@]}" root@"$PG" "runuser -u postgres -- $1"; }

fail=0
for db in n8n wikijs agent_memory; do
  pg "pg_dump -Fc $db" >"$OUT/$db.dump"
  counts "$db" >"$OUT/$db.counts"
  pg "dropdb --if-exists restorecheck_$db" </dev/null
  pg "createdb restorecheck_$db" </dev/null
  pg "pg_restore -d restorecheck_$db --exit-on-error" <"$OUT/$db.dump"
  restored=$(counts "restorecheck_$db")
  pg "dropdb restorecheck_$db" </dev/null
  info="$(du -h "$OUT/$db.dump" | cut -f1), таблиц $(wc -l <"$OUT/$db.counts"), строк $(awk '{s += $2} END {print s + 0}' "$OUT/$db.counts")"
  if [ "$restored" = "$(cat "$OUT/$db.counts")" ]; then
    echo "$db: $info - восстановление проверено, строки совпали"
  else
    echo "$db: $info - РАСХОЖДЕНИЕ после восстановления:"
    diff <(echo "$restored") "$OUT/$db.counts" || true
    fail=1
  fi
done
echo "дампы: $OUT"
exit "$fail"
