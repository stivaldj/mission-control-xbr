#!/usr/bin/env bash
set -euo pipefail

export PATH="$HOME/.nvm/versions/node/v22.22.0/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"

REPO_ROOT="$(cd "$(/usr/bin/dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
VOICEBOX_DIR="$REPO_ROOT/tools/voicebox"
VOICEBOX_BASE_URL="${VOICEBOX_BASE_URL:-http://127.0.0.1:17493}"
ADAPTER_PORT="${ADAPTER_PORT:-18000}"
ADAPTER_BASE_URL="http://127.0.0.1:${ADAPTER_PORT}"
GATEWAY_PORT="${GATEWAY_PORT:-18789}"
OPENCLAW_CONFIG="${OPENCLAW_CONFIG:-$HOME/.openclaw/openclaw.json}"
OPENCLAW_BIN="${OPENCLAW_BIN:-$HOME/.nvm/versions/node/v22.22.0/bin/openclaw}"

VOICEBOX_LOG="/tmp/voicebox-backend.log"
VOICEBOX_PID="/tmp/voicebox-backend.pid"
ADAPTER_LOG="/tmp/voicebox-adapter.log"
ADAPTER_PID="/tmp/voicebox-adapter.pid"
GATEWAY_LOG="/tmp/openclaw-gateway-voice.log"
GATEWAY_PID="/tmp/openclaw-gateway-voice.pid"

require_tools() {
  command -v curl >/dev/null
  command -v jq >/dev/null
  command -v sox >/dev/null
  [[ -x "$OPENCLAW_BIN" ]] || { echo "OpenClaw não encontrado em $OPENCLAW_BIN" >&2; exit 1; }
  [[ -x "$VOICEBOX_DIR/backend/venv/bin/python" ]] || {
    echo "Voicebox venv ausente. Rode: cd $VOICEBOX_DIR && make setup" >&2
    exit 1
  }
}

wait_http_ok() {
  local url="$1"
  local tries="${2:-20}"
  for _ in $(seq 1 "$tries"); do
    if curl -fsS "$url" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  return 1
}

start_voicebox_backend() {
  if curl -fsS "$VOICEBOX_BASE_URL/health" >/dev/null 2>&1; then
    echo "Voicebox backend já está online."
    return 0
  fi
  echo "Subindo Voicebox backend..."
  nohup "$VOICEBOX_DIR/backend/venv/bin/uvicorn" backend.main:app --app-dir "$VOICEBOX_DIR" --port 17493 \
    >"$VOICEBOX_LOG" 2>&1 &
  echo $! > "$VOICEBOX_PID"
  wait_http_ok "$VOICEBOX_BASE_URL/health" 30 || {
    echo "Falha ao subir Voicebox backend. Último log:" >&2
    tail -n 80 "$VOICEBOX_LOG" >&2 || true
    exit 1
  }
}

ensure_voice_profile() {
  local profiles_json profile_id sample_count sample_text sample_file
  profiles_json="$(curl -fsS "$VOICEBOX_BASE_URL/profiles")"
  profile_id="$(echo "$profiles_json" | jq -r '.[0].id // empty')"
  if [[ -z "$profile_id" ]]; then
    echo "Criando perfil de voz inicial no Voicebox..."
    profile_id="$(curl -fsS -X POST "$VOICEBOX_BASE_URL/profiles" \
      -H "Content-Type: application/json" \
      -d '{"name":"OpenClaw Voice","description":"Perfil para integração com OpenClaw","language":"pt"}' \
      | jq -r '.id')"
  fi
  [[ -n "$profile_id" ]] || { echo "Não foi possível obter profile_id do Voicebox." >&2; exit 1; }

  sample_count="$(curl -fsS "$VOICEBOX_BASE_URL/profiles/$profile_id/samples" | jq 'length')"
  if [[ "$sample_count" -eq 0 ]]; then
    echo "Adicionando sample de bootstrap no perfil $profile_id..."
    sample_text="Olá. Este é um perfil de voz para integrar OpenClaw com Voicebox."
    sample_file="/tmp/openclaw-voice-sample.aiff"
    /usr/bin/say -v Luciana -o "$sample_file" "$sample_text"
    curl -fsS -X POST "$VOICEBOX_BASE_URL/profiles/$profile_id/samples" \
      -F "file=@$sample_file" \
      -F "reference_text=$sample_text" >/dev/null
    rm -f "$sample_file"
  fi

  sample_count="$(curl -fsS "$VOICEBOX_BASE_URL/profiles/$profile_id/samples" | jq 'length')"
  [[ "$sample_count" -gt 0 ]] || { echo "Perfil sem samples após bootstrap." >&2; exit 1; }
  echo "$profile_id"
}

start_adapter() {
  local profile_id="$1"
  if curl -fsS "$ADAPTER_BASE_URL/health" >/dev/null 2>&1; then
    echo "Adapter já está online."
    return 0
  fi
  echo "Subindo adapter OpenAI->Voicebox..."
  nohup env \
    VOICEBOX_BASE_URL="$VOICEBOX_BASE_URL" \
    VOICEBOX_PROFILE_ID="$profile_id" \
    VOICEBOX_LANGUAGE="pt" \
    "$VOICEBOX_DIR/backend/venv/bin/python" -m uvicorn voicebox_openai_tts_adapter:app \
      --app-dir "$REPO_ROOT/scripts" \
      --host 127.0.0.1 \
      --port "$ADAPTER_PORT" \
    >"$ADAPTER_LOG" 2>&1 &
  echo $! > "$ADAPTER_PID"
  wait_http_ok "$ADAPTER_BASE_URL/health" 20 || {
    echo "Falha ao subir adapter. Último log:" >&2
    tail -n 80 "$ADAPTER_LOG" >&2 || true
    exit 1
  }
}

restart_gateway_with_tts_env() {
  local token
  token="$(jq -r '.gateway.auth.token // empty' "$OPENCLAW_CONFIG")"
  [[ -n "$token" ]] || { echo "gateway.auth.token ausente em $OPENCLAW_CONFIG" >&2; exit 1; }
  echo "Configurando env global de TTS no launchd..."
  launchctl setenv OPENAI_TTS_BASE_URL "$ADAPTER_BASE_URL/v1"
  launchctl setenv OPENAI_API_KEY "voicebox-local"
  export OPENAI_TTS_BASE_URL="$ADAPTER_BASE_URL/v1"
  export OPENAI_API_KEY="voicebox-local"
  echo "Reiniciando gateway (modo direto, sem registro MC)..."
  if lsof -t -i ":$GATEWAY_PORT" >/dev/null 2>&1; then
    kill -TERM "$(lsof -t -i ":$GATEWAY_PORT" | head -n 1)" 2>/dev/null || true
    sleep 1
  fi
  nohup env \
    OPENAI_TTS_BASE_URL="$OPENAI_TTS_BASE_URL" \
    OPENAI_API_KEY="$OPENAI_API_KEY" \
    "$OPENCLAW_BIN" gateway run --port "$GATEWAY_PORT" --token "$token" --bind lan --allow-unconfigured \
    >"$GATEWAY_LOG" 2>&1 &
  echo $! > "$GATEWAY_PID"
  for _ in $(seq 1 20); do
    if lsof -t -i ":$GATEWAY_PORT" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  echo "Gateway não subiu na porta $GATEWAY_PORT. Log:" >&2
  tail -n 120 "$GATEWAY_LOG" >&2 || true
  exit 1
}

gw_call() {
  local method="$1"
  local params="{}"
  if [[ $# -ge 2 ]]; then
    params="$2"
  fi
  local token
  token="$(jq -r '.gateway.auth.token // empty' "$OPENCLAW_CONFIG")"
  "$OPENCLAW_BIN" gateway call "$method" \
    --url "ws://127.0.0.1:${GATEWAY_PORT}" \
    --token "$token" \
    --params "$params" \
    --timeout 180000 \
    --json
}

configure_tts_provider() {
  echo "Ativando TTS no gateway..."
  gw_call "tts.setProvider" '{"provider":"openai"}' >/tmp/oc_tts_set_provider.json
  gw_call "tts.enable" '{}' >/tmp/oc_tts_enable.json
  gw_call "tts.status" '{}' >/tmp/oc_tts_status.json
  jq '.' /tmp/oc_tts_status.json
}

test_tts_convert() {
  echo "Executando teste real de conversão TTS..."
  local out audio_path provider
  out="$(gw_call "tts.convert" '{"text":"Teste de voz do OpenClaw com Voicebox."}')"
  echo "$out" > /tmp/oc_tts_convert.json
  audio_path="$(echo "$out" | jq -r '.audioPath // .result.audioPath // empty')"
  provider="$(echo "$out" | jq -r '.provider // .result.provider // empty')"
  [[ "$provider" == "openai" ]] || {
    echo "TTS não usou provider openai/adapter (provider atual: ${provider:-desconhecido})." >&2
    cat /tmp/oc_tts_convert.json >&2
    exit 1
  }
  [[ -n "$audio_path" ]] || { echo "Gateway não retornou audioPath." >&2; cat /tmp/oc_tts_convert.json >&2; exit 1; }
  [[ -s "$audio_path" ]] || { echo "Áudio retornado não existe ou está vazio: $audio_path" >&2; exit 1; }
  echo "Teste OK. Áudio gerado: $audio_path"
}

stop_all() {
  [[ -f "$ADAPTER_PID" ]] && kill "$(cat "$ADAPTER_PID")" 2>/dev/null || true
  [[ -f "$VOICEBOX_PID" ]] && kill "$(cat "$VOICEBOX_PID")" 2>/dev/null || true
  [[ -f "$GATEWAY_PID" ]] && kill "$(cat "$GATEWAY_PID")" 2>/dev/null || true
}

status_all() {
  echo "Voicebox: $(curl -fsS "$VOICEBOX_BASE_URL/health" >/dev/null 2>&1 && echo ONLINE || echo OFFLINE)"
  echo "Adapter:  $(curl -fsS "$ADAPTER_BASE_URL/health" >/dev/null 2>&1 && echo ONLINE || echo OFFLINE)"
  gw_call "tts.status" '{}' || true
}

start_all() {
  require_tools
  start_voicebox_backend
  local profile_id
  profile_id="$(ensure_voice_profile)"
  start_adapter "$profile_id"
  restart_gateway_with_tts_env
  configure_tts_provider
}

usage() {
  cat <<EOF
Uso: $(basename "$0") <start|test|status|stop>
  start   Sobe Voicebox + adapter e configura gateway para TTS provider=openai
  test    Executa tts.convert e valida arquivo de áudio gerado
  status  Mostra status dos serviços e tts.status do gateway
  stop    Encerra processos locais (voicebox/backend e adapter) iniciados por este script
EOF
}

cmd="${1:-}"
case "$cmd" in
  start)
    start_all
    ;;
  test)
    require_tools
    test_tts_convert
    ;;
  status)
    require_tools
    status_all
    ;;
  stop)
    stop_all
    ;;
  *)
    usage
    exit 1
    ;;
esac
