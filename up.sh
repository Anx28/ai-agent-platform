#!/usr/bin/env bash
# Один проход: токены -> тип по API -> init -> plan -> страж -> apply -> адреса.
#
#     ./up.sh            # первое создание: ровно 8 ресурсов
#     ./up.sh pick       # только выбор локации и типов по API, ничего не создаёт
#     ./up.sh replace    # пересоздать 4 сервера (правка user_data), остальное не трогать
#
# Тип для Ollama: по умолчанию хотим cx33 (4/8 ГБ, под модели 4B). Если вместе с cx23 для остальных
# его нигде нет - Ollama встаёт на cx23 с громким предупреждением, а не ошибкой.
#   OLLAMA_PREF=cx43 ./up.sh              # другой желаемый тип
#   OLLAMA_PREF= ./up.sh                  # не пытаться, Ollama на базовом типе
#   TF_VAR_ollama_server_type=cx33 ./up.sh   # жёсткое требование: нет типа - ошибка
#
# Токены берутся из pass (см. env.sh) и держатся только в окружении ЭТОГО процесса.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .run

MODE="${1:-create}"
case "$MODE" in create | pick | replace) ;; *) echo "режим: create | pick | replace"; exit 1 ;; esac

# plan.json содержит значения переменных, в том числе чувствительные
trap 'rm -f .run/tfplan .run/plan.json' EXIT

# До перенаправления вывода: промпт (если он понадобится) должен быть виден в терминале
source ./env.sh

exec > >(tee -a .run/up.log) 2>&1
echo
echo "=== up.sh $MODE $(date -Is)"

# api <путь>: токен подаётся через stdin curl (-K -), в аргументах процесса его нет
api() {
  curl -fsS -K - "https://api.hetzner.cloud/v1/$1" <<<"header = \"Authorization: Bearer $TF_VAR_hcloud_token\""
}

# avail_in <тип> <локация> -> 0, если тип доступен в локации
# Фильтр ?name= вместо листинга: у Hetzner per_page максимум 50, хвост списка теряется молча.
avail_in() {
  api "server_types?name=$1" \
    | jq -e --arg l "$2" '.server_types[0].locations | any(.[]; .name == $l and .available)' >/dev/null 2>&1
}

# --- ключ лабы ---------------------------------------------------------------
if [ "$MODE" != pick ] && [ ! -f ~/.ssh/light_ed25519 ]; then
  ssh-keygen -q -t ed25519 -f ~/.ssh/light_ed25519 -C light-lab -N ""
  echo "создан ключ лабы ~/.ssh/light_ed25519"
fi

# --- 1. Что реально можно заказать: по API, а не по памяти -------------------
BASE="${TF_VAR_server_type:-cx23}"
if [ -n "${TF_VAR_ollama_server_type:-}" ]; then
  PREF="$TF_VAR_ollama_server_type"; STRICT=1
else
  PREF="${OLLAMA_PREF-cx33}"; STRICT=0
fi

loc="${TF_VAR_location:-}"
ollama_type="${PREF:-$BASE}"

if [ "$MODE" = replace ]; then
  # Живые ВМ: локация и тип Ollama берутся у них. Молча искать новое нельзя: смена локации
  # пересоздаёт все серверы, смена типа Ollama - рескейл, а страж режима replace (4 замены)
  # не отличит их от правки user_data. Так уже вышло 20.10 с локацией.
  if [ -z "$loc" ]; then
    loc=$(api "servers?label_selector=project%3Dlight" \
      | jq -r '.servers[0] | (.location.name // .datacenter.location.name) // empty')
  fi
  ollama_type=$(api "servers?label_selector=role%3Dollama" | jq -r '.servers[0].server_type.name // empty')
  if [ -z "${TF_VAR_server_type:-}" ]; then
    BASE=$(api "servers?label_selector=role%3Dpostgres" | jq -r '.servers[0].server_type.name // empty')
    [ -n "$BASE" ] || { echo "ОШИБКА: не удалось определить тип живой ВМ postgres"; exit 1; }
  fi
  echo "живые ВМ (по API): локация ${loc:-не найдена}, Ollama ${ollama_type:-не найдена}"
  if [ -z "$loc" ] || [ -z "$ollama_type" ]; then
    echo "ОШИБКА: не удалось определить локацию или тип Ollama живых ВМ. В режиме replace поиск запрещён."
    exit 1
  fi
elif [ -z "$loc" ]; then
  echo "базовый тип: $BASE; Ollama: ${PREF:-как базовый}$([ "$STRICT" = 1 ] && echo ' (жёстко)')"
  # а) локация, где доступны ВСЕ желаемые типы
  for l in hel1 fsn1 nbg1; do
    b=0; o=0
    if avail_in "$BASE" "$l"; then b=1; fi
    if [ -z "$PREF" ] || avail_in "$PREF" "$l"; then o=1; fi
    echo "  $l: $BASE=$([ $b = 1 ] && echo есть || echo нет)${PREF:+, $PREF=$([ $o = 1 ] && echo есть || echo нет)}"
    if [ "$b" = 1 ] && [ "$o" = 1 ]; then loc=$l; ollama_type="${PREF:-$BASE}"; break; fi
  done
  # б) запасной вариант: Ollama на базовом типе
  if [ -z "$loc" ] && [ "$STRICT" = 0 ]; then
    for l in hel1 fsn1 nbg1; do
      if avail_in "$BASE" "$l"; then
        loc=$l; ollama_type=$BASE
        echo "ВНИМАНИЕ: $PREF вместе с $BASE нигде нет, Ollama встаёт на $BASE ($l). Модели 4B на 4 ГБ не влезут."
        break
      fi
    done
  fi
fi

if [ -z "$loc" ]; then
  echo "ОШИБКА: ни в hel1, ни в fsn1, ни в nbg1 нет нужных типов (база $BASE, Ollama ${PREF:-$BASE})"
  echo "Дороже, но есть другие линейки. Посмотреть выбор без создания, например:"
  echo "  TF_VAR_server_type=cpx22 OLLAMA_PREF=cpx32 ./up.sh pick     # 2/4 ГБ базовые, 4/8 ГБ под Ollama"
  exit 1
fi
export TF_VAR_location="$loc"
export TF_VAR_server_type="$BASE"
export TF_VAR_ollama_server_type="$ollama_type"
echo "выбрано: локация $TF_VAR_location, база $TF_VAR_server_type, Ollama $TF_VAR_ollama_server_type"

if [ "$MODE" = pick ]; then
  echo "режим pick: ничего не создано"
  exit 0
fi

# --- 2. init / validate / plan -----------------------------------------------
echo "state: $TF_HTTP_ADDRESS"
case "$TF_HTTP_ADDRESS" in
  */light-vms) ;;
  *) echo "ОШИБКА: state не light-vms - затрёт состояние соседнего стека"; exit 1 ;;
esac

terraform init -input=false
terraform fmt >/dev/null
terraform validate
terraform plan -input=false -out=.run/tfplan

# --- 3. Страж: применяем ровно то, что ожидали -------------------------------
terraform show -json .run/tfplan > .run/plan.json
creates=$(jq '[.resource_changes[] | select(.mode=="managed" and .change.actions==["create"])] | length' .run/plan.json)
replaces=$(jq '[.resource_changes[] | select(.mode=="managed" and .type=="hcloud_server" and (.change.actions==["delete","create"] or .change.actions==["create","delete"]))] | length' .run/plan.json)
others=$(jq '[.resource_changes[] | select(.mode=="managed"
  and .change.actions!=["no-op"] and .change.actions!=["create"]
  and (.type!="hcloud_server" or (.change.actions!=["delete","create"] and .change.actions!=["create","delete"])))] | length' .run/plan.json)
echo "план: создать $creates, пересоздать серверов $replaces, прочего $others"

if [ "$MODE" = create ]; then
  want="создать 8, пересоздать 0, прочего 0"; ok=$([ "$creates" = 8 ] && [ "$replaces" = 0 ] && [ "$others" = 0 ] && echo 1 || echo 0)
else
  want="создать 0, пересоздать 4, прочего 0"; ok=$([ "$creates" = 0 ] && [ "$replaces" = 4 ] && [ "$others" = 0 ] && echo 1 || echo 0)
fi
if [ "$ok" != 1 ]; then
  echo "ОШИБКА: план не совпал с ожидаемым для режима $MODE ($want). Не применяю."
  exit 1
fi

# --- 4. apply сохранённого плана и адреса -------------------------------------
terraform apply -input=false .run/tfplan
terraform output -json vms > .run/vms.json
echo
echo "готово: $(jq -r 'keys | join(", ")' .run/vms.json)"
echo "apply завершился - это ещё не готовность. Дальше: ./verify.sh"
