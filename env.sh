#!/usr/bin/env bash
# Переменные сессии лабы light-vms. Запускать через source, не ./ :
#     source env.sh
#
# Токены берутся по порядку:
#   1. уже лежат в окружении - не трогаем;
#   2. из pass (зашифрованное хранилище; ключ открывает gpg-agent, кэш на несколько часов);
#   3. иначе спрашиваем (read -rs), но только если есть терминал.
# Значения нигде не печатаются и в файлы не пишутся. Никогда не вписывай токены сюда:
# файл лежит в репозитории.
#
# Заполнить хранилище один раз:
#     pass insert light/hcloud-token     # Hetzner API token (Read & Write)
#     pass insert light/gitlab-token     # GitLab token, scope api (backend state)
# Разблокировать на рабочее окно (парольная фраза gpg, кэш 4 часа):
#     pass show light/hcloud-token >/dev/null

# --- настройки: номер проекта GitLab и логин (config.local.sh, не в git) ---
_here=$(dirname "${BASH_SOURCE[0]}")
[ -f "$_here/config.local.sh" ] && . "$_here/config.local.sh"
: "${GITLAB_PROJECT_ID:?задай в config.local.sh, пример - config.example.sh}"
: "${GITLAB_USER:?задай в config.local.sh, пример - config.example.sh}"

# --- backend: GitLab-managed Terraform state ---
export TF_HTTP_ADDRESS="https://gitlab.com/api/v4/projects/${GITLAB_PROJECT_ID}/terraform/state/light-vms"
export TF_HTTP_LOCK_ADDRESS="${TF_HTTP_ADDRESS}/lock"
export TF_HTTP_UNLOCK_ADDRESS="${TF_HTTP_ADDRESS}/lock"
export TF_HTTP_LOCK_METHOD="POST"
export TF_HTTP_UNLOCK_METHOD="DELETE"
export TF_HTTP_USERNAME="$GITLAB_USER"

# pinentry-curses (запрос парольной фразы gpg) должен знать терминал
if [ -t 0 ]; then
  GPG_TTY=$(tty)
  export GPG_TTY
fi

# _secret <имя в pass> <приглашение>: печатает значение в stdout, return 1 если взять негде.
# Без терминала и без разблокированного pass тихо не спрашивает и не виснет: просто отказ.
_secret() {
  local v=""
  if command -v pass >/dev/null 2>&1; then
    v=$(timeout 60 pass show "$1" 2>/dev/null | head -n1) || v=""
    if [ -n "$v" ]; then
      printf '%s' "$v"
      return 0
    fi
  fi
  if [ -t 0 ]; then
    read -rs -p "$2" v
    echo >&2
    printf '%s' "$v"
    return 0
  fi
  return 1
}

if [ -z "${TF_HTTP_PASSWORD:-}" ]; then
  if ! TF_HTTP_PASSWORD=$(_secret light/gitlab-token "GitLab token (scope api): "); then
    echo "ОШИБКА: нет GitLab-токена. Разблокируй: pass show light/gitlab-token >/dev/null" >&2
    return 1 2>/dev/null || exit 1
  fi
  export TF_HTTP_PASSWORD
fi

if [ -z "${TF_VAR_hcloud_token:-}" ]; then
  if ! TF_VAR_hcloud_token=$(_secret light/hcloud-token "Hetzner API token (Read & Write): "); then
    echo "ОШИБКА: нет Hetzner-токена. Разблокируй: pass show light/hcloud-token >/dev/null" >&2
    return 1 2>/dev/null || exit 1
  fi
  export TF_VAR_hcloud_token
fi

echo "готово: backend -> проект $GITLAB_PROJECT_ID, токены в окружении этой сессии"

# --- firewall: твой публичный адрес ---
# Меняется у большинства провайдеров. Если доступ к ВМ вдруг пропал -
# первым делом перепроверить его и сделать terraform apply.
export TF_VAR_admin_ip="$(curl -s --max-time 10 ifconfig.me)/32"
echo "admin_ip: $TF_VAR_admin_ip"
