#!/usr/bin/env bash
# PostgreSQL на ВМ postgres. Идемпотентно: повторный запуск ничего не ломает.
#
#     bash/pg-setup.sh
#
# Нужны: .run/vms.json (его оставляет up.sh) и pass (пароли ролей).
# Токены Hetzner/GitLab не нужны. Пароли ролей генерируются здесь, кладутся в pass
# (light/pg/<роль>) и на ВМ едут через stdin: в аргументах команд и в истории их нет.
set -euo pipefail
cd "$(dirname "$0")/.."

J=.run/vms.json
[ -s "$J" ] || { echo "нет $J - сначала ./up.sh"; exit 1; }

KEY=~/.ssh/light_ed25519
KH=~/.ssh/known_hosts_light
SSH=(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KH" -o ConnectTimeout=8 -o BatchMode=yes)
PUB=$(jq -r '.postgres.public_ip' "$J")
PRIV=$(jq -r '.postgres.private_ip' "$J")
SUBNET="${SUBNET:-10.20.1.0/24}"
ROLES=(n8n wikijs agent_memory)

echo "== 1. Пароли ролей в pass (light/pg/<роль>)"
for r in "${ROLES[@]}"; do
  if [ -f ~/.password-store/light/pg/"$r".gpg ]; then
    echo "  $r: уже есть"
  else
    # hex, а не base64: пароль потом пойдёт в строки подключения, спецсимволы там ломают разбор
    openssl rand -hex 24 | pass insert -m -f "light/pg/$r" >/dev/null
    echo "  $r: создан"
  fi
done

echo
echo "== 2. Клиент psql на ВМ n8n и wikijs (для проверок изнутри подсети)"
for n in n8n wikijs; do
  ip=$(jq -r --arg n "$n" '.[$n].public_ip' "$J")
  "${SSH[@]}" root@"$ip" 'timeout 300 cloud-init status --wait >/dev/null 2>&1 || true
    dpkg -s postgresql-client >/dev/null 2>&1 || { export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a; apt-get update -qq; apt-get install -y -qq postgresql-client >/dev/null; }
    echo "  '"$n"': $(psql --version)"'
done

echo
echo "== 3. PostgreSQL на postgres ($PUB, приватный $PRIV)"
"${SSH[@]}" root@"$PUB" bash -s -- "$PRIV" "$SUBNET" <<'REMOTE'
set -euo pipefail
PRIV=$1
SUBNET=$2
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a

# apt держит блокировку, пока cloud-init ставит пакеты
timeout 300 cloud-init status --wait >/dev/null 2>&1 || true

if ! dpkg -s postgresql >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq postgresql >/dev/null
fi
PGV=$(ls /etc/postgresql | sort -V | tail -1)
CONF=/etc/postgresql/$PGV/main
echo "  версия: $(psql --version | awk '{print $3}'), конфиг: $CONF"

# Замок 2: слушать localhost и приватный адрес, не '*'. Отдельный файл в conf.d
# (include_dir есть в postgresql.conf Debian) - тот же шаблон потом ляжет в Ansible.
grep -q "^include_dir = 'conf.d'" "$CONF/postgresql.conf" || { echo "ОШИБКА: в postgresql.conf нет include_dir conf.d"; exit 1; }
restart=0
want="listen_addresses = 'localhost,$PRIV'"
if [ "$(cat "$CONF/conf.d/10-listen.conf" 2>/dev/null || true)" != "$want" ]; then
  echo "$want" > "$CONF/conf.d/10-listen.conf"
  restart=1
fi

# Замок 3: pg_hba, по правилу на пару "роль - база" из подсети. Читается сверху вниз,
# срабатывает первое подходящее; широких правил для подсети в файле нет.
MARK="# --- доступ из подсети ВМ по паре роль-база ---"
if ! grep -qE "доступ из подсети ВМ" "$CONF/pg_hba.conf"; then
  {
    echo
    echo "$MARK"
    for r in n8n wikijs agent_memory; do
      printf '%-7s %-13s %-13s %-16s %s\n' host "$r" "$r" "$SUBNET" scram-sha-256
    done
  } >> "$CONF/pg_hba.conf"
fi

systemctl enable postgresql >/dev/null 2>&1 || true
systemctl start postgresql
# listen_addresses применяется только рестартом; reload его не подхватит
if [ "$restart" = 1 ]; then systemctl restart postgresql; fi

for _ in $(seq 1 30); do
  pg_isready -q && break
  sleep 1
done
pg_isready -q || { echo "ОШИБКА: PostgreSQL не отвечает за 30 с"; journalctl -u postgresql -n 20 --no-pager; exit 1; }

psql_c() { runuser -u postgres -- psql -v ON_ERROR_STOP=1 -qtAX "$@"; }
for r in n8n wikijs agent_memory; do
  [ "$(psql_c -c "SELECT count(*) FROM pg_roles WHERE rolname='$r'")" = 1 ] || psql_c -c "CREATE ROLE $r LOGIN"
  # OWNER обязателен: с PostgreSQL 15 без него приложение падает на миграциях (permission denied for schema public)
  [ "$(psql_c -c "SELECT count(*) FROM pg_database WHERE datname='$r'")" = 1 ] || psql_c -c "CREATE DATABASE $r OWNER $r"
done

# pg_hba подхватывается reload; файл с ошибкой НЕ применяется, сервер живёт на старых правилах
psql_c -c "SELECT pg_reload_conf()" >/dev/null
sleep 1
bad=$(psql_c -c "SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL")
if [ "$bad" != 0 ]; then
  echo "ОШИБКА: pg_hba.conf с ошибками, правила НЕ применены:"
  psql_c -c "SELECT line_number, error FROM pg_hba_file_rules WHERE error IS NOT NULL"
  exit 1
fi

# Установка пароля: пароль читается из stdin, а не из аргументов. printf - встроенная
# команда bash, значит пароля нет и в argv ни одного процесса.
cat > /usr/local/sbin/pg-setpw.sh <<'EOS'
#!/bin/bash
set -eu
role=$1
read -r PW
[ -n "$PW" ] || { echo "пустой пароль" >&2; exit 1; }
printf "ALTER ROLE %s PASSWORD '%s';\n" "$role" "$PW" | runuser -u postgres -- psql -q -v ON_ERROR_STOP=1
EOS
chmod 700 /usr/local/sbin/pg-setpw.sh

echo "  слушает: $(ss -ltnH 'sport = :5432' | awk '{print $4}' | sort | tr '\n' ' ')"
echo "  log_statement=$(psql_c -c 'SHOW log_statement'), password_encryption=$(psql_c -c 'SHOW password_encryption')"
echo "  pg_hba, наши правила:"
grep -E "^host +(n8n|wikijs|agent_memory) " "$CONF/pg_hba.conf" | sed 's/^/    /'
REMOTE

echo
echo "== 4. Пароли ролей на сервере (из pass через stdin)"
for r in "${ROLES[@]}"; do
  pass show "light/pg/$r" | "${SSH[@]}" root@"$PUB" /usr/local/sbin/pg-setpw.sh "$r"
  echo "  $r: задан"
done
"${SSH[@]}" root@"$PUB" "runuser -u postgres -- psql -qtAX -c \"SELECT '  ' || rolname || ': ' || left(rolpassword, 14) FROM pg_authid WHERE rolname IN ('n8n','wikijs','agent_memory') ORDER BY 1\""

echo
echo "готово. Дальше: ./pg-check.sh"
