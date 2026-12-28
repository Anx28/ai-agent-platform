#!/usr/bin/env bash
# Docker и Wiki.js на ВМ wikijs, база wikijs на ВМ postgres. Идемпотентно.
#
#     bash/wiki-setup.sh
#
# Нужны: .run/vms.json, pg-setup.sh уже отработал, разблокированный pass.
# Мастер первичной настройки (администратор, адрес сайта) проходится руками в UI.
set -euo pipefail
cd "$(dirname "$0")/.."

J=.run/vms.json
[ -s "$J" ] || { echo "нет $J - сначала ./up.sh"; exit 1; }
KEY=~/.ssh/light_ed25519
KH=~/.ssh/known_hosts_light
SSH=(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KH" -o ConnectTimeout=8 -o BatchMode=yes)
IP=$(jq -r '.wikijs.public_ip' "$J")
PG_PUB=$(jq -r '.postgres.public_ip' "$J")
PG_PRIV=$(jq -r '.postgres.private_ip' "$J")
# Ветка 2.x: стабильная, 3.x только вышла. Последний 2.x на 27.12.2026
VER="${WIKI_VERSION:-2.5.315}"

echo "== Docker на ВМ wikijs"
"${SSH[@]}" root@"$IP" bash -s <<'REMOTE'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1
if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq docker.io docker-compose-v2 >/dev/null
fi
systemctl enable --now docker >/dev/null 2>&1
docker --version
REMOTE

echo
echo "== Конфиг и секреты на ВМ"
"${SSH[@]}" root@"$IP" 'install -d -m 700 /opt/wiki'
"${SSH[@]}" root@"$IP" 'cat > /opt/wiki/compose.yaml' <wiki/compose.yaml
db_pw=$(pass show light/pg/wikijs)
[ -n "$db_pw" ] || { echo "ОШИБКА: pass не отдал пароль (разблокирован?)"; exit 1; }
# printf встроенный: пароля нет в argv
printf 'WIKI_VERSION=%s\nDB_HOST=%s\nDB_PASSWORD=%s\n' "$VER" "$PG_PRIV" "$db_pw" |
  "${SSH[@]}" root@"$IP" 'umask 077; cat > /opt/wiki/.env'
unset db_pw
echo "  /opt/wiki/compose.yaml, /opt/wiki/.env (600)"

echo
echo "== Wiki.js $VER"
"${SSH[@]}" root@"$IP" bash -s <<'REMOTE'
set -euo pipefail
cd /opt/wiki
docker compose pull -q </dev/null
docker compose up -d --wait --wait-timeout 300 </dev/null >/dev/null 2>&1 || { docker compose logs --tail 40; exit 1; }
docker compose ps --format '{{.Name}}  {{.Image}}  {{.Status}}' </dev/null
docker compose logs --no-log-prefix wiki </dev/null | grep -E -i 'database|error|setup|listening' | tail -8
REMOTE

echo
echo "== Что появилось в базе wikijs"
"${SSH[@]}" root@"$PG_PUB" 'runuser -u postgres -- psql -d wikijs -qtAX' <<'SQL'
SELECT 'таблиц в public: ' || count(*) FROM information_schema.tables WHERE table_schema = 'public';
SELECT 'подключений от ' || client_addr || ': ' || count(*) FROM pg_stat_activity WHERE datname = current_database() AND client_addr IS NOT NULL GROUP BY client_addr;
SQL
