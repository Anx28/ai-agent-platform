#!/bin/bash
# Приватная сеть Hetzner подключается к ВМ "на горячую". Если интерфейс появился
# ПОСЛЕ того, как cloud-init сгенерировал netplan, он остаётся unmanaged и без
# адреса. Это гонка: на одной и той же конфигурации у части ВМ адрес есть, у
# части нет (20.10.2026: 1 из 4 с адресом, cloud-init при этом рапортует done).
#
# Скрипт идемпотентен: если адрес уже на месте, ничего не трогает.
# Любое ожидание с потолком и внятной ошибкой.
set -eu

META=http://169.254.169.254/hetzner/v1/metadata/private-networks
INFO=$(curl -fsS --max-time 10 "$META") || { echo "ОШИБКА: метадата $META недоступна"; exit 1; }
MAC=$(echo "$INFO" | awk '/mac_address:/ {print $2; exit}')
IP=$(echo "$INFO" | awk '/^- ip:/ {print $3; exit}')
if [ -z "$MAC" ] || [ -z "$IP" ]; then
  echo "ОШИБКА: метадата не отдала MAC/IP приватной сети:"
  echo "$INFO"
  exit 1
fi

have_link() { ip -br link | grep -qiF "$MAC"; }
have_ip() { ip -4 -br addr | grep -qF "$IP"; }

# 1. Интерфейс вообще появился?
for _ in $(seq 1 30); do
  if have_link; then break; fi
  sleep 2
done
if ! have_link; then
  echo "ОШИБКА: интерфейс с MAC $MAC не появился за 60 с"
  ip -br link
  exit 1
fi

# 2. Адрес уже есть (cloud-init успел) - ничего не трогаем
if have_ip; then
  echo "приватный адрес $IP уже на месте"
  exit 0
fi

# 3. Иначе: конфиг по MAC (имя интерфейса не хардкодим, оно зависит от типа машины)
cat > /etc/netplan/60-private.yaml <<NETPLAN
network:
  version: 2
  ethernets:
    private:
      match:
        macaddress: "$MAC"
      dhcp4: true
NETPLAN
chmod 600 /etc/netplan/60-private.yaml
netplan apply

for _ in $(seq 1 30); do
  if have_ip; then break; fi
  sleep 2
done
if ! have_ip; then
  echo "ОШИБКА: приватный адрес $IP не поднялся за 60 с"
  ip -br addr
  networkctl --no-pager list
  exit 1
fi
echo "приватный адрес $IP поднят через netplan (60-private.yaml)"
