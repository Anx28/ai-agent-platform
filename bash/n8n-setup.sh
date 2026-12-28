#!/usr/bin/env bash
# Docker и n8n на ВМ n8n. Идемпотентно.
#
#     bash/n8n-setup.sh simple   # самый простой запуск, увидеть UI
#     bash/n8n-setup.sh          # compose, данные в PostgreSQL
#
# Нужны: .run/vms.json (оставляет up.sh), pg-setup.sh уже отработал, разблокированный pass.
# Пароль базы и ключ шифрования едут на ВМ через stdin в /opt/n8n/.env (600).
set -euo pipefail
cd "$(dirname "$0")/.."

J=.run/vms.json
[ -s "$J" ] || { echo "нет $J - сначала ./up.sh"; exit 1; }

MODE="${1:-postgres}"
case "$MODE" in simple | postgres) ;; *) echo "режим: simple | postgres"; exit 1 ;; esac

KEY=~/.ssh/light_ed25519
KH=~/.ssh/known_hosts_light
SSH=(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KH" -o ConnectTimeout=8 -o BatchMode=yes)
IP=$(jq -r '.n8n.public_ip' "$J")
PG_PUB=$(jq -r '.postgres.public_ip' "$J")
PG_PRIV=$(jq -r '.postgres.private_ip' "$J")
# Версия запинована: стабильный релиз на 27.12.2026 (тег совпадал с stable по digest)
VER="${N8N_VERSION:-3.7.6}"
REDIS_VER="${REDIS_VERSION:-8.12.2-alpine}"
WORKERS="${N8N_WORKER_CONCURRENCY:-5}"

echo "== Docker на ВМ n8n"
"${SSH[@]}" root@"$IP" bash -s <<'REMOTE'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1
if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq docker.io docker-compose-v2 >/dev/null
fi
systemctl enable --now docker >/dev/null 2>&1
docker --version
docker compose version
echo "MTU интерфейсов: $(ip -o link | awk '/enp|eth/ {print $2 $5}' | tr '\n' ' ')"
REMOTE

if [ "$MODE" = simple ]; then
  echo
  echo "== docker run без тома и без базы"
  "${SSH[@]}" root@"$IP" bash -s -- "$VER" <<'REMOTE'
set -euo pipefail
docker rm -f n8n-simple >/dev/null 2>&1 || true
docker run -d --name n8n-simple -p 127.0.0.1:5678:5678 "n8nio/n8n:$1" >/dev/null
for _ in $(seq 1 60); do
  curl -fsS -m 3 http://127.0.0.1:5678/healthz >/dev/null 2>&1 && break
  sleep 3
done
echo "healthz: $(curl -fsS -m 3 http://127.0.0.1:5678/healthz)"
echo "UI: HTTP $(curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:5678/)"
docker ps --format '{{.Names}}  {{.Image}}  {{.Status}}  {{.Ports}}'
REMOTE
  exit 0
fi

echo
echo "== Ключ шифрования n8n в pass (light/n8n/encryption-key)"
if [ -f ~/.password-store/light/n8n/encryption-key.gpg ]; then
  echo "  уже есть"
else
  openssl rand -hex 32 | pass insert -m -f light/n8n/encryption-key >/dev/null
  echo "  создан"
fi

echo
echo "== Конфиг и секреты на ВМ"
"${SSH[@]}" root@"$IP" 'install -d -m 700 /opt/n8n'
"${SSH[@]}" root@"$IP" 'cat > /opt/n8n/compose.yaml' <n8n/compose.yaml
db_pw=$(pass show light/pg/n8n)
enc_key=$(pass show light/n8n/encryption-key)
[ -n "$db_pw" ] && [ -n "$enc_key" ] || { echo "ОШИБКА: pass не отдал секреты (разблокирован?)"; exit 1; }
# printf встроенный: значений нет в argv ни одного процесса
printf 'N8N_VERSION=%s\nREDIS_VERSION=%s\nN8N_WORKER_CONCURRENCY=%s\nDB_HOST=%s\nDB_PASSWORD=%s\nN8N_ENCRYPTION_KEY=%s\n' "$VER" "$REDIS_VER" "$WORKERS" "$PG_PRIV" "$db_pw" "$enc_key" |
  "${SSH[@]}" root@"$IP" 'umask 077; cat > /opt/n8n/.env'
unset db_pw enc_key
echo "  /opt/n8n/compose.yaml, /opt/n8n/.env (600)"

echo
echo "== compose с PostgreSQL"
"${SSH[@]}" root@"$IP" bash -s <<'REMOTE'
set -euo pipefail
docker rm -f n8n-simple >/dev/null 2>&1 || true
cd /opt/n8n
docker compose pull -q
docker compose up -d --remove-orphans --wait --wait-timeout 300 || { docker compose logs --tail 40; exit 1; }
docker compose ps --format '{{.Name}}  {{.Image}}  {{.Status}}'
REMOTE

echo
echo "== Что появилось в базе n8n"
"${SSH[@]}" root@"$PG_PUB" 'runuser -u postgres -- psql -d n8n -qtAX -c "SELECT '"'"'  таблиц в public: '"'"' || count(*) FROM information_schema.tables WHERE table_schema = '"'"'public'"'"'"'
"${SSH[@]}" root@"$PG_PUB" 'runuser -u postgres -- psql -d n8n -qtAX -c "SELECT '"'"'  подключений от '"'"' || client_addr || '"'"': '"'"' || count(*) FROM pg_stat_activity WHERE datname = current_database() AND client_addr IS NOT NULL GROUP BY client_addr"'
