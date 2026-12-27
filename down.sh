#!/usr/bin/env bash
# Снос лабы light-vms со стражем и доказательством по API.
#
#     ./down.sh            # по умолчанию ничего не сносит: показывает план и итог стража
#     ./down.sh destroy    # снести и ДОКАЗАТЬ по API, что счёт остановлен
#
# Токены берутся из pass (см. env.sh).
#
# Страж (если хоть одно не выполнено - ничего не сносится):
#   1. план состоит только из удалений;
#   2. удаляются только ресурсы этого стека: сервер, сеть, подсеть, firewall, SSH-ключ;
#   3. у каждого удаляемого ресурса с метками есть project=light;
#   4. множество серверов в плане равно множеству серверов с меткой project=light по API:
#      Terraform не снесёт чужое и не оставит наше.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .run

MODE="${1:-plan}"
case "$MODE" in plan | destroy) ;; *) echo "режим: plan (по умолчанию) | destroy"; exit 1 ;; esac

# в сохранённом плане и его JSON лежат значения переменных, в том числе чувствительные
trap 'rm -f .run/destroy.tfplan .run/destroy.json' EXIT

source ./env.sh

exec > >(tee -a .run/down.log) 2>&1
echo
echo "=== down.sh $MODE $(date -Is)"

case "$TF_HTTP_ADDRESS" in
  */light-vms) ;;
  *) echo "ОШИБКА: state не light-vms - снесёт не то"; exit 1 ;;
esac

# api <путь>: токен подаётся через stdin curl (-K -), в аргументах процесса его нет
api() {
  curl -fsS -K - "https://api.hetzner.cloud/v1/$1" <<<"header = \"Authorization: Bearer $TF_VAR_hcloud_token\""
}
# count <ресурс> [селектор]: число объектов по API (meta, не длина страницы)
count() {
  api "$1?per_page=50${2:+&label_selector=$2}" | jq '.meta.pagination.total_entries'
}

# --- 1. Что есть сейчас: по API, не по state -----------------------------------
echo "== 1. Что есть сейчас (API)"
srv_all=$(count servers)
srv_mine=$(count servers 'project%3Dlight')
echo "  серверов в проекте токена: $srv_all, из них наших (project=light): $srv_mine"
if [ "$srv_all" != "$srv_mine" ]; then
  echo "  В ПРОЕКТЕ ЕСТЬ ЧУЖИЕ СЕРВЕРЫ - они не затрагиваются, снос идёт только по меткам и по state:"
  api "servers?per_page=50" | jq -r '.servers[] | select(.labels.project != "light") | "    чужой: \(.name) (\(.server_type.name), \(.location.name))"'
fi
api "servers?label_selector=project%3Dlight" | jq -r '.servers[] | "    \(.name)\t\(.server_type.name)\t\(.location.name)\t\(.status)"'

# Локация для plan -destroy неважна, но переменная обязана иметь значение
loc=$(api "servers?label_selector=project%3Dlight" | jq -r '.servers[0] | (.location.name // .datacenter.location.name) // empty')
export TF_VAR_location="${loc:-hel1}"

# --- 2. План сноса -------------------------------------------------------------
echo
echo "== 2. План сноса"
terraform init -input=false >/dev/null
terraform plan -destroy -input=false -no-color -out=.run/destroy.tfplan | grep -E "will be destroyed|^Plan:|No changes" || true
terraform show -json .run/destroy.tfplan > .run/destroy.json

# --- 3. Страж ------------------------------------------------------------------
echo
echo "== 3. Страж"
ALLOWED='["hcloud_server","hcloud_network","hcloud_network_subnet","hcloud_firewall","hcloud_ssh_key"]'
LABELED='["hcloud_server","hcloud_network","hcloud_firewall","hcloud_ssh_key"]'
total=$(jq '[.resource_changes[] | select(.mode=="managed" and .change.actions==["delete"])] | length' .run/destroy.json)
nondel=$(jq '[.resource_changes[] | select(.mode=="managed" and .change.actions!=["delete"] and .change.actions!=["no-op"])] | length' .run/destroy.json)
foreign=$(jq --argjson a "$ALLOWED" '[.resource_changes[] | select(.mode=="managed" and .change.actions==["delete"] and ((.type as $t | $a | index($t)) == null))] | length' .run/destroy.json)
unlabeled=$(jq --argjson l "$LABELED" '[.resource_changes[] | select(.mode=="managed" and .change.actions==["delete"] and ((.type as $t | $l | index($t)) != null) and (.change.before.labels.project != "light"))] | length' .run/destroy.json)
plan_srv=$(jq -r '[.resource_changes[] | select(.mode=="managed" and .type=="hcloud_server" and .change.actions==["delete"]) | .change.before.id | tostring] | sort | join(" ")' .run/destroy.json)
api_srv=$(api "servers?per_page=50&label_selector=project%3Dlight" | jq -r '[.servers[].id | tostring] | sort | join(" ")')

echo "  удалений в плане: $total; не-удалений: $nondel; ресурсов вне стека: $foreign; без метки project=light: $unlabeled"
echo "  серверы в плане: ${plan_srv:-нет}"
echo "  серверы по API:  ${api_srv:-нет}"

if [ "$total" = 0 ]; then
  echo "  Сносить нечего: в state пусто."
elif [ "$nondel" != 0 ] || [ "$foreign" != 0 ] || [ "$unlabeled" != 0 ] || [ "$plan_srv" != "$api_srv" ]; then
  echo "ОШИБКА: страж не пропустил. Ничего не снесено."
  exit 1
else
  echo "  страж пройден"
fi

if [ "$MODE" = plan ]; then
  echo
  echo "режим plan: ничего не снесено. Снести: ./down.sh destroy"
  exit 0
fi

# --- 4. Снос -------------------------------------------------------------------
if [ "$total" != 0 ]; then
  echo
  echo "== 4. Снос (применяется сохранённый план)"
  terraform apply -input=false -no-color .run/destroy.tfplan
fi

# --- 5. Доказательство по API: источник истины, а не вывод terraform ----------------
echo
echo "== 5. Проверка по API"
left=0
printf '  %-15s %-14s %s\n' "ресурс" "наши (метка)" "всего в проекте"
for r in servers networks firewalls ssh_keys primary_ips volumes load_balancers floating_ips; do
  mine=$(count "$r" 'project%3Dlight')
  all=$(count "$r")
  printf '  %-15s %-14s %s\n' "$r" "$mine" "$all"
  if [ "$mine" != 0 ]; then left=$((left + 1)); fi
done
# Ключ Hetzner и подсеть проверяем ещё и по имени: метки у них могут не оказаться
if [ "$(api 'ssh_keys?name=light-lab-key' | jq '.ssh_keys | length')" != 0 ]; then
  echo "  ОСТАЛСЯ ssh-ключ light-lab-key"
  left=$((left + 1))
fi
orph=$(api "primary_ips?per_page=50" | jq '.meta.pagination.total_entries')
if [ "$orph" != 0 ]; then
  echo "  Внимание: в проекте остались primary IP ($orph) - проверь, не осиротевшие ли после наших серверов (платные):"
  api "primary_ips?per_page=50" | jq -r '.primary_ips[] | "    \(.name)\t\(.ip)\tназначен: \(.assignee_id // "никому")"'
fi

# Локальные следы снесённых ВМ: их адреса больше недействительны
rm -f .run/vms.json ~/.ssh/known_hosts_light
echo "  удалены локальные .run/vms.json и ~/.ssh/known_hosts_light"

echo
if [ "$left" = 0 ]; then
  echo "ИТОГ: наших ресурсов в Hetzner НОЛЬ. Счёт по этому стеку остановлен."
else
  echo "ИТОГ: ОСТАЛИСЬ НАШИ РЕСУРСЫ ($left). Счёт может идти - разберись по таблице выше."
  exit 1
fi
