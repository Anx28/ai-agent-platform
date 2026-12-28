#!/usr/bin/env bash
# Docker, Ollama и модель на ВМ ollama. Идемпотентно.
#
#     bash/ollama-setup.sh
#     OLLAMA_MODEL=qwen3.5:2b bash/ollama-setup.sh   # другая модель
#
# Нужны: .run/vms.json (оставляет up.sh). Секретов не использует.
# Проверка из контейнера n8n требует, чтобы n8n-setup.sh уже отработал.
set -euo pipefail
cd "$(dirname "$0")/.."

J=.run/vms.json
[ -s "$J" ] || { echo "нет $J - сначала ./up.sh"; exit 1; }

KEY=~/.ssh/light_ed25519
KH=~/.ssh/known_hosts_light
SSH=(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KH" -o ConnectTimeout=8 -o BatchMode=yes)
IP=$(jq -r '.ollama.public_ip' "$J")
PRIV=$(jq -r '.ollama.private_ip' "$J")
N8N_PUB=$(jq -r '.n8n.public_ip' "$J")
# Версия запинована: стабильный релиз на 27.12.2026 (тег совпадал с latest по digest)
VER="${OLLAMA_VERSION:-0.40.26}"
MODEL="${OLLAMA_MODEL:-qwen3.5:0.8b}"

echo "== Docker на ВМ ollama"
"${SSH[@]}" root@"$IP" bash -s <<'REMOTE'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1
if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq docker.io docker-compose-v2 >/dev/null
fi
systemctl enable --now docker >/dev/null 2>&1
docker --version
echo "vCPU: $(nproc), память: $(free -h | awk '/^Mem:/ {print $2}'), свободно на диске: $(df -h --output=avail / | tail -1 | tr -d ' ')"
REMOTE

echo
echo "== Ollama $VER"
"${SSH[@]}" root@"$IP" 'install -d -m 755 /opt/ollama'
"${SSH[@]}" root@"$IP" 'cat > /opt/ollama/compose.yaml' <ollama/compose.yaml
printf 'OLLAMA_VERSION=%s\nPRIVATE_IP=%s\n' "$VER" "$PRIV" | "${SSH[@]}" root@"$IP" 'cat > /opt/ollama/.env'
"${SSH[@]}" root@"$IP" bash -s -- "$MODEL" <<'REMOTE'
set -euo pipefail
MODEL=$1
cd /opt/ollama
docker compose pull -q </dev/null
docker compose up -d --wait --wait-timeout 240 </dev/null >/dev/null 2>&1 || { docker compose logs --tail 40; exit 1; }
docker compose ps --format '{{.Name}}  {{.Image}}  {{.Status}}' </dev/null

echo
echo "== Модель $MODEL"
docker compose exec -T ollama ollama pull "$MODEL" </dev/null >/dev/null 2>&1
docker compose exec -T ollama ollama list </dev/null

echo
echo "== Проверка через CLI"
docker compose exec -T ollama ollama run --think=false "$MODEL" "Ответь одним предложением: что такое PostgreSQL?" </dev/null 2>/dev/null
REMOTE

echo
echo "== Проверка через API с ВМ n8n по приватной сети"
"${SSH[@]}" root@"$N8N_PUB" bash -s -- "$PRIV" "$MODEL" <<'REMOTE'
set -euo pipefail
jq -n --arg m "$2" '{model: $m, prompt: "Ответь одним предложением: зачем нужен Docker?", stream: false, think: false}' |
  curl -fsS --max-time 600 "http://$1:11434/api/generate" -d @- |
  jq -r '"ответ: \(.response)",
         "токенов в ответе: \(.eval_count), токенов/с: \((.eval_count / (.eval_duration / 1e9)) * 10 | round / 10)",
         "всего, с: \((.total_duration / 1e9) * 10 | round / 10), из них загрузка модели: \((.load_duration / 1e9) * 10 | round / 10)"'
if [ -f /opt/n8n/compose.yaml ]; then
  cd /opt/n8n
  docker compose exec -T n8n-web node -e "fetch('http://$1:11434/api/tags').then(r=>r.json()).then(d=>console.log('из контейнера n8n видны модели: '+d.models.map(m=>m.name).join(', '))).catch(e=>{console.log('из контейнера n8n НЕДОСТУПНО: '+e.message);process.exit(1)})" </dev/null
fi
REMOTE

echo
echo "== Снаружи порт 11434 должен быть закрыт"
if timeout 3 bash -c "exec 3<>/dev/tcp/$IP/11434" 2>/dev/null; then
  echo "ОШИБКА: 11434 открыт из интернета"
  exit 1
fi
echo "закрыт"
