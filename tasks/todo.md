# TODO - Instalação Voicebox para Mission Control

## Plano
- [x] Mapear pré-requisitos do `voicebox` e estratégia de instalação no contexto do `mission-control`
- [x] Clonar `https://github.com/jamiepine/voicebox` em local apropriado dentro do workspace
- [x] Instalar dependências e configurar variáveis/arquivos necessários
- [x] Executar o `voicebox` localmente e validar health/funcionamento básico
- [x] Registrar instruções objetivas de uso para integração com agentes do OpenClaw

## Revisão
- Repositório clonado em `tools/voicebox`.
- Setup concluído com `make setup` (bun + venv Python + dependências backend/MLX).
- Dependência de sistema `sox` instalada via Homebrew (`brew install sox`).
- Healthcheck validado com backend em execução:
  - `GET http://127.0.0.1:17493/health` retornou `status=healthy` e `backend_type=mlx`.
- Guia de integração registrado em `docs/openclaw-voicebox.md`.

---

# TODO - Integração OpenClaw TTS com Voicebox

## Plano
- [ ] Implementar adaptador local OpenAI TTS (`/v1/audio/speech`) para bridge com Voicebox
- [ ] Criar script de orquestração (start/stop/status/test) para Voicebox + adapter + gateway
- [ ] Configurar gateway para usar provider `openai` com `OPENAI_TTS_BASE_URL` local
- [ ] Validar fluxo fim a fim com `openclaw gateway call tts.convert`

## Revisão
- Pendente
