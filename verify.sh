#!/usr/bin/env bash
# Готовность и связность. Токены не нужны: адреса берутся из .run/vms.json,
# который оставил up.sh.
#
#     ./verify.sh
set -euo pipefail
cd "$(dirname "$0")"

J=.run/vms.json
[ -s "$J" ] || { echo "нет $J - сначала ./up.sh"; exit 1; }

KEY=~/.ssh/light_ed25519
KH=~/.ssh/known_hosts_light   # отдельный: Hetzner переиспользует IP, в общем known_hosts будет мусор
SSH=(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KH" -o ConnectTimeout=8 -o BatchMode=yes)

names=$(jq -r 'keys[]' "$J")
pub() { jq -r --arg n "$1" '.[$n].public_ip' "$J"; }
prv() { jq -r --arg n "$1" '.[$n].private_ip' "$J"; }

echo "== 1. SSH и cloud-init (потолок: 6 мин на SSH, 5 мин на cloud-init, на каждую ВМ)"
bad=0
for n in $names; do
  ip=$(pub "$n"); ok=0
  # адрес мог принадлежать другой ВМ из прошлого запуска: запись в known_hosts_light устарела
  ssh-keygen -R "$ip" -f "$KH" >/dev/null 2>&1 || true
  for _ in $(seq 1 72); do
    if "${SSH[@]}" root@"$ip" true 2>/dev/null; then ok=1; break; fi
    sleep 5
  done
  [ "$ok" = 1 ] || { echo "ОШИБКА: $n ($ip) не отвечает по SSH за 6 мин"; exit 1; }
  # Критерий: cloud-init без ошибок, пакеты стоят, приватный адрес на интерфейсе
  if ! "${SSH[@]}" root@"$ip" 'timeout 300 cloud-init status --wait >/dev/null 2>&1; rc=$?
    priv=$(ip -br addr | grep -o "10\.20\.1\.[0-9]*" | head -1 || true)
    tools=$(command -v nc >/dev/null && command -v jq >/dev/null && echo ok || echo НЕТ)
    # пакеты по роли из cloud-init
    if [ "'"$n"'" = postgres ]; then
      dpkg -s postgresql >/dev/null 2>&1 || tools=НЕТ
    else
      docker compose version >/dev/null 2>&1 || tools=НЕТ
    fi
    printf "%-9s cloud-init rc=%s | %s | пакеты: %s | приватный адрес: %s\n" "'"$n"'" "$rc" "$(cloud-init status | head -1)" "$tools" "$priv"
    # Известная гонка: cloud-init падает на init-local, пока у интерфейса приватной сети нет имени.
    # Прощается только эта ошибка; пакеты и адрес всё равно проверяются ниже.
    if [ "$rc" != 0 ] && grep -q "in sys_dev_path" /var/log/cloud-init.log &&
      cloud-init status --format=json | jq -e ".errors | unique | length == 1 and (.[0] | startswith(\"can only concatenate str\"))" >/dev/null; then
      echo "          предупреждение: гонка cloud-init с приватной сетью (init-local)"
      rc=0
    fi
    [ "$rc" = 0 ] && [ "$tools" = ok ] && [ -n "$priv" ]'; then
    bad=$((bad + 1))
  fi
done

echo
echo "== 2. Матрица связности по приватной сети (строка = откуда, столбец = куда)"
printf "%-10s" "от \\ к"; for t in $names; do printf "%-10s" "$t"; done; echo
fails=0
for s in $names; do
  printf "%-10s" "$s"
  for t in $names; do
    if [ "$s" = "$t" ]; then printf "%-10s" "-"; continue; fi
    r=$("${SSH[@]}" root@"$(pub "$s")" "ping -c1 -W2 -q $(prv "$t") >/dev/null 2>&1 && echo OK || echo FAIL" || echo SSH-FAIL)
    [ "$r" = OK ] || fails=$((fails + 1))
    printf "%-10s" "$r"
  done
  echo
done

echo
echo "== 3. Снаружи (из WSL) открыт только SSH: порты 80, 5432, 5678 должны молчать"
leaks=0
for n in $names; do
  ip=$(pub "$n")
  for p in 22 80 5432 5678; do
    if timeout 3 bash -c "exec 3<>/dev/tcp/$ip/$p" 2>/dev/null; then st=открыт; else st=закрыт; fi
    if [ "$p" = 22 ] && [ "$st" != открыт ]; then leaks=$((leaks + 1)); fi
    if [ "$p" != 22 ] && [ "$st" = открыт ]; then leaks=$((leaks + 1)); fi
    printf "%-9s %-16s порт %-5s %s\n" "$n" "$ip" "$p" "$st"
  done
done

echo
echo "ИТОГ: неудачных пар связности = $fails из 12; отклонений во внешних портах = $leaks; ВМ без чистого cloud-init или адреса = $bad"
[ "$fails" = 0 ] && [ "$leaks" = 0 ] && [ "$bad" = 0 ]
