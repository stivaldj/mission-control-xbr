# OpenClaw + Voicebox (Instalação Local)

## Local da instalação

- Repositório instalado em: `tools/voicebox`
- API local do Voicebox: `http://127.0.0.1:17493`

## Pré-requisitos usados nesta máquina

- `bun` (já disponível em `/opt/homebrew/bin/bun`)
- `python3.13` (usado para venv do backend)
- `sox` (instalado com `brew install sox`)

## Como subir o backend de voz

```bash
cd /Users/joseoliveira/CODING/mission-control/tools/voicebox
PATH="/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH" ./backend/venv/bin/uvicorn backend.main:app --port 17493
```

## Validação mínima

```bash
curl -s http://127.0.0.1:17493/health
```

Resposta esperada (campos principais):

- `"status": "healthy"`
- `"backend_type": "mlx"` (Apple Silicon) ou `"pytorch"` (outros ambientes)

## Integração do OpenClaw (endpoint)

- Configure seus agentes para usar o endpoint REST local:
  - Base URL: `http://127.0.0.1:17493`
  - Geração: `POST /generate`
  - Perfis de voz: `POST /profiles`, `GET /profiles`

Exemplo de chamada:

```bash
curl -X POST http://127.0.0.1:17493/generate \
  -H "Content-Type: application/json" \
  -d '{"text":"Olá, missão iniciada.","profile_id":"SEU_PROFILE_ID","language":"pt"}'
```
