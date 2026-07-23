#!/usr/bin/env bash
#
# Instalador da instância on-prem do Memorax (#123 / ADR 0018).
#
# Uso:
#   ./install.sh                         # interativo (pergunta a URL externa)
#   EXTERNAL_URL=https://m.empresa.com ./install.sh    # não-interativo
#
# Idempotente: se já existe um .env, os secrets são PRESERVADOS (reexecução só re-sobe a stack).
set -euo pipefail
cd "$(dirname "$0")"

log() { printf '\033[1;36m[install]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[install] %s\033[0m\n' "$*" >&2; exit 1; }

# ── 1. Pré-requisitos ────────────────────────────────────────────────────────
command -v docker >/dev/null 2>&1 || die "Docker não encontrado. Instale o Docker Engine."
docker compose version >/dev/null 2>&1 || die "Docker Compose v2 não encontrado (docker compose)."
command -v openssl >/dev/null 2>&1 || die "openssl não encontrado (necessário p/ gerar secrets)."

ENV_FILE=".env"

# ── 2. Gera o .env com secrets (só na primeira vez) ──────────────────────────
if [ -f "$ENV_FILE" ]; then
  log ".env já existe — preservando os secrets (idempotente)."
else
  log "Primeira instalação: gerando .env com secrets aleatórios."

  ext="${EXTERNAL_URL:-}"
  if [ -z "$ext" ]; then
    if [ -t 0 ]; then
      read -rp "URL externa da instância [http://localhost:3000]: " ext
    else
      log "EXTERNAL_URL não informado e sem terminal — usando http://localhost:3000 (trial local)."
    fi
    ext="${ext:-http://localhost:3000}"
  fi

  # Validação de setup (#124): EXTERNAL_URL absoluta; aviso em HTTP (cookie SameSite=None/Secure).
  case "$ext" in
    http://*|https://*) ;;
    *) die "EXTERNAL_URL inválida ('$ext') — deve ser absoluta, começando com http:// ou https://." ;;
  esac
  case "$ext" in
    http://*) log "AVISO: EXTERNAL_URL em HTTP — cookie SameSite=None/Secure não vale (login só no navegador, sem app desktop). Prefira HTTPS atrás de um proxy TLS." ;;
  esac

  pgpass="$(openssl rand -hex 16)"
  miniouser="memorax"
  miniopass="$(openssl rand -hex 16)"

  umask 077
  cat > "$ENV_FILE" <<EOF
# Gerado por install.sh — contém SECRETS. Não commitar. Reexecuções preservam este arquivo.
MEMORAX_SELF_HOSTED=true
EXTERNAL_URL=$ext

# Versão a instalar: uma tag publicada (ex.: v0.1.0) ou 'latest' (imagem mais recente do ghcr).
# 'local' = build da fonte do repo (só para desenvolvimento). O upgrade.sh atualiza esta linha.
MEMORAX_VERSION=${MEMORAX_VERSION:-latest}
MEMORAX_BACKUP=on
MEMORAX_UPDATE_CHECK=on

# Licença de instância (blob assinado emitido pela Memorax). Sem ela, a instância DEGRADA
# (leitura/busca seguem; novas ingestões e geração ficam bloqueadas). Cole e reinicie para ativar.
MEMORAX_LICENSE=

BETTER_AUTH_SECRET=$(openssl rand -base64 32)
ENCRYPTION_KEY=$(openssl rand -hex 32)
WORKER_INTERNAL_TOKEN=$(openssl rand -hex 16)

POSTGRES_USER=memorax
POSTGRES_PASSWORD=$pgpass
POSTGRES_DB=memorax
DATABASE_URL=postgresql://memorax:$pgpass@postgres:5432/memorax

REDIS_URL=redis://redis:6379

AWS_ACCESS_KEY_ID=$miniouser
AWS_SECRET_ACCESS_KEY=$miniopass
AWS_REGION=auto
S3_BUCKET=memorax-uploads
S3_ENDPOINT=http://minio:9000
S3_FORCE_PATH_STYLE=true

OPENAI_API_KEY=
ANTHROPIC_API_KEY=
OPENROUTER_API_KEY=
EMBEDDING_MODEL=text-embedding-3-small

EMAIL_FROM=
RESEND_API_KEY=
EOF
  log ".env criado (chmod 600)."
fi

# ── 3. Sobe a stack (perfil bundled = serviços de dados embutidos) ───────────
# Versão publicada → PUXA a imagem do ghcr (o cliente não precisa do código-fonte). 'local' → build.
VERSION="$(grep '^MEMORAX_VERSION=' "$ENV_FILE" | cut -d= -f2-)"; VERSION="${VERSION:-latest}"
if [ "$VERSION" = "local" ]; then
  log "MEMORAX_VERSION=local — build da fonte + up (perfil bundled)…"
  docker compose --profile bundled up -d --build
else
  log "Puxando imagens ($VERSION) do ghcr.io/memoraxapp + up (perfil bundled)…"
  docker compose --profile bundled pull web worker memorax-migrate \
    || die "pull falhou — confirme que as imagens ghcr.io/memoraxapp/{web,worker}:$VERSION existem e são públicas (release publicado?)."
  docker compose --profile bundled up -d
fi

ext_url="$(grep '^EXTERNAL_URL=' "$ENV_FILE" | cut -d= -f2-)"
log "Pronto. Acesse: $ext_url"
log "O primeiro usuário a logar vira o OPERADOR da instância (admin)."
