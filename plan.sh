#!/usr/bin/env bash
# Проверка дрейфа: terraform plan без применения.
#
#     ./plan.sh
#
# Код возврата: 0 - "No changes", 2 - есть изменения, 1 - ошибка.
# Токены берутся из pass (см. env.sh); без разблокированного хранилища и терминала скрипт откажет.
set -euo pipefail
cd "$(dirname "$0")"

source ./env.sh

# api <путь>: токен подаётся через stdin curl (-K -), в аргументах процесса его нет
api() {
  curl -fsS -K - "https://api.hetzner.cloud/v1/$1" <<<"header = \"Authorization: Bearer $TF_VAR_hcloud_token\""
}

# Локация живых ВМ - по API, а не по умолчанию: смена локации = пересоздание всех серверов,
# и plan с неверной локацией показал бы именно это.
loc="${TF_VAR_location:-}"
if [ -z "$loc" ]; then
  loc=$(api "servers?label_selector=project%3Dlight" \
    | jq -r '.servers[0] | (.location.name // .datacenter.location.name) // empty')
fi
if [ -z "$loc" ]; then
  echo "ОШИБКА: ВМ с меткой project=light не найдены - сверять нечего"
  exit 1
fi
export TF_VAR_location="$loc"
echo "локация живых ВМ: $loc"

# Базовый тип тоже берём у живой ВМ: тип по умолчанию из variables.tf может отличаться
# от того, что реально заказано, и plan показал бы ложный дрейф или упал на precondition.
if [ -z "${TF_VAR_server_type:-}" ]; then
  live_base=$(api "servers?label_selector=role%3Dpostgres" | jq -r '.servers[0].server_type.name // empty')
  if [ -n "$live_base" ]; then
    export TF_VAR_server_type="$live_base"
    echo "базовый тип живых ВМ: $live_base"
  fi
fi

# Тип Ollama тоже берём у живой ВМ: после up.sh он может быть не базовым (cx33), и plan
# с типом по умолчанию показал бы ложный дрейф (рескейл Ollama).
if [ -z "${TF_VAR_ollama_server_type:-}" ]; then
  live_oll=$(api "servers?label_selector=role%3Dollama" \
    | jq -r '.servers[0].server_type.name // empty')
  if [ -n "$live_oll" ]; then
    export TF_VAR_ollama_server_type="$live_oll"
    echo "тип Ollama живой ВМ: $live_oll"
  fi
fi

terraform init -input=false >/dev/null

set +e
terraform plan -input=false -detailed-exitcode
rc=$?
set -e

case "$rc" in
  0) echo; echo "ИТОГ: No changes - код и реальность совпадают" ;;
  2) echo; echo "ИТОГ: ЕСТЬ ИЗМЕНЕНИЯ (дрейф или правка кода) - смотри план выше" ;;
  *) echo; echo "ИТОГ: ошибка plan (код $rc)" ;;
esac
exit "$rc"
