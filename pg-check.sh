#!/usr/bin/env bash
# Лестница ошибок. По тексту ошибки подключения видно слой, который отказал:
# таймаут -> Cloud Firewall, Connection refused -> нет слушателя (listen_addresses),
# no pg_hba.conf entry -> правило pg_hba, password authentication failed -> пароль.
#
#     ./pg-check.sh
#
# Нужны .run/vms.json и pass (пароли ролей, разблокированный). Пароль в аргументы не попадает.
set -euo pipefail
cd "$(dirname "$0")"

J=.run/vms.json
[ -s "$J" ] || { echo "нет $J - сначала ./up.sh"; exit 1; }
KEY=~/.ssh/light_ed25519
KH=~/.ssh/known_hosts_light
SSH=(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KH" -o ConnectTimeout=8 -o BatchMode=yes)
ip_pub() { jq -r --arg n "$1" '.[$n].public_ip' "$J"; }
PG_PUB=$(ip_pub postgres)
PG_PRIV=$(jq -r '.postgres.private_ip' "$J")

bad=0
# check <имя> <слой> <ожидаемый шаблон> <фактический текст>
check() {
  local ok="ДА"
  if ! printf '%s' "$4" | grep -qiE "$3"; then ok="НЕТ"; bad=$((bad + 1)); fi
  printf '%-4s %-34s ожидали /%s/\n     получили: %s   [совпало: %s]\n' "$1" "$2" "$3" "$4" "$ok"
}
# первая строка ответа psql/ssh без переводов строк
first() { head -n1 | tr -d '\r'; }

# psql на ВМ <vm> к <host>, БД <db>, роль <role>, пароль на stdin (пустой stdin = "x")
remote_psql() { # vm host db role -> stdout: первая строка stderr+stdout; пароль читается со stdin
  local vm=$1 host=$2 db=$3 role=$4
  "${SSH[@]}" root@"$(ip_pub "$vm")" \
    "read -r PGPASSWORD; export PGPASSWORD; psql -w \"host=$host dbname=$db user=$role connect_timeout=5\" -qtAX -c 'SELECT 1' 2>&1" | first || true
}

echo "== Опыты (сначала ожидание, потом факт)"
echo

# А. Снаружи, из WSL: Cloud Firewall отбрасывает пакет молча
t0=$(date +%s)
set +e
timeout 5 bash -c "exec 3<>/dev/tcp/$PG_PUB/5432" 2>/dev/null
rc=$?
set -e
dt=$(( $(date +%s) - t0 ))
case "$rc" in
  124) res="таймаут через ${dt} с (пакет отброшен)" ;;
  0) res="ПОРТ ОТКРЫТ" ;;
  *) res="отказ за ${dt} с (дошёл до хоста)" ;;
esac
check "А" "WSL -> публичный IP :5432 (замок 1)" "таймаут" "$res"

# Б. С самой ВМ postgres на её публичный адрес: свой адрес доставляется локально,
# firewall не участвует, виден чистый замок 2 (listen_addresses)
res=$(echo x | remote_psql postgres "$PG_PUB" n8n n8n)
check "Б" "postgres -> свой публичный IP (замок 2)" "Connection refused" "$res"

# В. Чужая пара внутри подсети: пакет дошёл, слушатель есть, правила нет
res=$(echo x | remote_psql n8n "$PG_PRIV" wikijs n8n)
check "В" "n8n VM: роль n8n -> база wikijs (замок 3)" "no pg_hba.conf entry" "$res"

# Г. Своя пара, неверный пароль
res=$(echo wrong | remote_psql n8n "$PG_PRIV" n8n n8n)
check "Г" "n8n VM: роль n8n, неверный пароль" "password authentication failed" "$res"

# Д. Свои пары с верным паролем, с ВМ, откуда они и должны приходить
echo
for pair in "n8n:n8n:n8n" "n8n:agent_memory:agent_memory" "wikijs:wikijs:wikijs"; do
  IFS=: read -r vm db role <<<"$pair"
  res=$(pass show "light/pg/$role" | "${SSH[@]}" root@"$(ip_pub "$vm")" \
    "read -r PGPASSWORD; export PGPASSWORD; psql -w \"host=$PG_PRIV dbname=$db user=$role connect_timeout=5\" -qtAX -c 'SELECT current_user, current_database(), inet_server_addr(), inet_client_addr()' 2>&1" | first || true)
  client=$(jq -r --arg v "$vm" '.[$v].private_ip' "$J")
  check "Д" "$vm VM: роль $role -> база $db" "^$role\|$db\|$PG_PRIV\|$client" "$res"
done

# Е. Несуществующая база. Правило pg_hba у нас "по паре", поэтому по сети ответ тот же,
# что в опыте В: сервер отказывает ДО того, как проверит, существует ли база.
echo
res=$(echo x | remote_psql n8n "$PG_PRIV" nodb n8n)
check "Е1" "n8n VM: роль n8n -> база nodb (сеть)" "no pg_hba.conf entry" "$res"
# Через локальное правило "local all postgres peer" (поле базы = all) тот же запрос доходит дальше
res=$("${SSH[@]}" root@"$PG_PUB" "runuser -u postgres -- psql -d nodb -qtAX -c 'SELECT 1' 2>&1" | first || true)
check "Е2" "postgres VM: сокет, база nodb (all)" "database \"nodb\" does not exist" "$res"

echo
if [ "$bad" = 0 ]; then
  echo "ИТОГ: все опыты дали ожидаемый текст ошибки; слои разведены"
else
  echo "ИТОГ: расхождений с ожиданием: $bad (это находка, а не обязательно поломка: смотри 'получили')"
fi
[ "$bad" = 0 ]
