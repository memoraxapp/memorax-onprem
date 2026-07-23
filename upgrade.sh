#!/usr/bin/env bash
#
# Upgrade orquestrado da instância on-prem (on-prem-upgrade #133 / ADR 0020).
#
# Uso:
#   MEMORAX_VERSION=v1.2.0 ./upgrade.sh      # atualiza para a tag publicada v1.2.0 (recomendado)
#   ./upgrade.sh                             # rebuild local (MEMORAX_VERSION=local) — para desenvolvimento
#
# Fluxo (com DOWNTIME — a ADR 0020 prioriza segurança, não HA): preparar imagem → PARAR o app →
# backup (pg_dump) → migração dedicada → subir serviços novos → HEALTH-GATE. Em falha (migração OU
# health-gate): restaura o banco do dump e sobe a versão anterior, e aborta.
#
# Backup: LIGADO por padrão no Postgres embutido; MEMORAX_BACKUP=off para Postgres externo gerenciado
# (aí o backup/PITR e o rollback do banco são responsabilidade do cliente).
set -euo pipefail
cd "$(dirname "$0")"

log()  { printf '\033[1;36m[upgrade]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[upgrade] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[upgrade] %s\033[0m\n' "$*" >&2; exit 1; }

[ -f .env ] || die ".env não encontrado — rode o install.sh primeiro."
command -v docker >/dev/null 2>&1 || die "Docker não encontrado."
docker compose version >/dev/null 2>&1 || die "Docker Compose v2 não encontrado."
# curl é OBRIGATÓRIO: o health-gate depende dele. Sem curl, o gate falharia sempre e dispararia um
# rollback destrutivo num upgrade saudável — melhor abortar já, antes de tocar em qualquer coisa.
command -v curl >/dev/null 2>&1 || die "curl não encontrado (necessário para o health-gate)."

# Lê uma chave do .env (última ocorrência vence; cut -f2- preserva '=' no valor).
envget() { grep "^$1=" .env | cut -d= -f2- | tail -1 || true; }

DB_URL="$(envget DATABASE_URL)"
PG_USER="$(envget POSTGRES_USER)"; PG_USER="${PG_USER:-memorax}"
PG_DB="$(envget POSTGRES_DB)";     PG_DB="${PG_DB:-memorax}"
WEB_PORT="$(envget WEB_PORT)";     WEB_PORT="${WEB_PORT:-3000}"

# Postgres embutido? (o DATABASE_URL do bundle aponta para o host 'postgres'.) Proxy do modo bundled:
# instalação embutida tem PG/Redis/MinIO no bundle; externa aponta tudo para fora.
BUNDLED_PG=false
case "$DB_URL" in *@postgres:*) BUNDLED_PG=true ;; esac

# Só ativa o perfil "bundled" (sobe PG/Redis/MinIO embutidos) quando é instalação embutida — senão um
# upgrade em modo externo subiria serviços parasitas (e o MinIO disputaria portas 9000/9001).
PROFILE_ARGS=""
[ "$BUNDLED_PG" = true ] && PROFILE_ARGS="--profile bundled"
COMPOSE="docker compose $PROFILE_ARGS"

PREV_VERSION="$(envget MEMORAX_VERSION)"; PREV_VERSION="${PREV_VERSION:-local}"
NEW_VERSION="${MEMORAX_VERSION:-$PREV_VERSION}"
BACKUP="${MEMORAX_BACKUP:-on}"
export MEMORAX_VERSION="$NEW_VERSION"
DUMP=""

log "Upgrade: $PREV_VERSION → $NEW_VERSION  (bundled_pg=$BUNDLED_PG)"

# Espera o Postgres embutido aceitar conexão (bounded ~60s).
wait_pg() {
  local i
  for i in $(seq 1 30); do
    $COMPOSE exec -T postgres pg_isready -U "$PG_USER" -d "$PG_DB" >/dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}

# Restaura o banco ao estado do dump (recria o BANCO INTEIRO — não só o schema public: o ledger do
# Drizzle vive no schema `drizzle`, então dropar só `public` deixaria o ledger inconsistente). DROP
# DATABASE ... WITH (FORCE) (PG13+) encerra conexões; o dump plain recria public+drizzle+extensão+dados.
rollback_db() {
  if [ -z "$DUMP" ] || [ ! -f "$DUMP" ]; then
    warn "Sem dump local (backup externo/desligado) — a restauração do banco é sua (PITR)."
    return
  fi
  log "Restaurando o banco do dump ($DUMP)…"
  $COMPOSE stop web worker memorax-migrate >/dev/null 2>&1 || true
  $COMPOSE up -d postgres || warn "não consegui subir o postgres para restaurar."
  wait_pg || warn "Postgres não respondeu para restaurar — restaure manualmente: $DUMP"
  $COMPOSE exec -T postgres psql -U "$PG_USER" -d postgres -v ON_ERROR_STOP=1 \
    -c "DROP DATABASE IF EXISTS \"$PG_DB\" WITH (FORCE);" -c "CREATE DATABASE \"$PG_DB\";" \
    || warn "recriação do banco falhou — restauração pode ficar inconsistente."
  if $COMPOSE exec -T postgres psql -U "$PG_USER" -d "$PG_DB" -v ON_ERROR_STOP=1 -q < "$DUMP"; then
    log "Banco restaurado ao estado anterior."
  else
    warn "restauração do dump reportou erros — verifique manualmente ($DUMP)."
  fi
}

# Sobe a versão ANTERIOR de volta e aborta.
abort_to_prev() {
  export MEMORAX_VERSION="$PREV_VERSION"
  if [ "$PREV_VERSION" = "$NEW_VERSION" ]; then
    warn "Origem e destino são a MESMA versão ('$PREV_VERSION') — o CÓDIGO não é revertido (só o banco)."
    warn "Para rollback de código, faça upgrade por TAG (MEMORAX_VERSION=vX), não pela build local."
  fi
  log "Subindo a versão anterior ($PREV_VERSION)…"
  $COMPOSE up -d || warn "falha ao subir a versão anterior — veja: docker compose ps / logs."
  die "$1"
}

# ── 1. Prepara a imagem alvo ─────────────────────────────────────────────────
if [ "$NEW_VERSION" = "local" ]; then
  log "Build local das imagens…"
  $COMPOSE build web worker memorax-migrate
else
  log "Puxando imagens da tag $NEW_VERSION…"
  $COMPOSE pull web worker memorax-migrate || die "pull da tag $NEW_VERSION falhou — nada tocado."
fi

# ── 2. Garante o Postgres embutido de pé (para backup E migração) ────────────
if [ "$BUNDLED_PG" = true ]; then
  $COMPOSE up -d postgres
  wait_pg || die "Postgres embutido não respondeu — abortando ANTES de migrar (nada tocado)."
fi

# ── 3. PARA o app ANTES do backup (ponto de restore limpo; início do downtime) ────
# Sem escritas concorrentes durante o dump → um rollback restaura o estado EXATO de pré-upgrade,
# sem perda silenciosa de dados escritos durante migração/gate.
log "Parando web/worker (início do downtime do upgrade)…"
$COMPOSE stop web worker >/dev/null 2>&1 || true

# ── 4. Backup (pg_dump) ──────────────────────────────────────────────────────
if [ "$BUNDLED_PG" = true ] && [ "$BACKUP" != "off" ]; then
  mkdir -p backups
  DUMP="backups/pre-upgrade-$(date -u +%Y%m%dT%H%M%SZ).sql"
  log "Backup do Postgres embutido → $DUMP"
  $COMPOSE exec -T postgres pg_dump -U "$PG_USER" "$PG_DB" > "$DUMP" \
    || { rm -f "$DUMP"; DUMP=""; abort_to_prev "pg_dump falhou — abortando (nada migrado)."; }
  log "Backup ok ($(wc -c < "$DUMP" | tr -d ' ') bytes)."
elif [ "$BUNDLED_PG" = true ] && [ "$BACKUP" = "off" ]; then
  warn "Postgres EMBUTIDO com MEMORAX_BACKUP=off — SEM ponto de rollback do banco: se o health-gate"
  warn "falhar, o schema migrado NÃO será revertido (código antigo rodaria sobre schema novo)."
else
  warn "Backup pulado (Postgres externo) — o backup/PITR e o rollback do banco são responsabilidade sua."
fi

# ── 5. Migração dedicada (pgvector + DDL + jobs de dados) ─────────────────────
log "Rodando o passo de migração…"
if ! $COMPOSE run --rm memorax-migrate; then
  warn "Migração falhou — revertendo."
  rollback_db
  abort_to_prev "Upgrade abortado (migração falhou). Revertido para $PREV_VERSION."
fi

# ── 6. Sobe os serviços novos ────────────────────────────────────────────────
log "Subindo web/worker ($NEW_VERSION)…"
$COMPOSE up -d

# ── 7. Health-gate (bounded ~120s) — LIVENESS: HTTP 200 = app de pé (DB alcançável) ──────────
# NÃO exige Redis (um blip de Redis não deve disparar rollback destrutivo). O corpo reporta ok|degraded só p/ log.
HEALTH_URL="http://localhost:$WEB_PORT/api/healthz"
log "Health-gate: $HEALTH_URL"
healthy=false
for i in $(seq 1 40); do
  code="$(curl -s -o /tmp/mmx-health.json -w '%{http_code}' --max-time 5 "$HEALTH_URL" 2>/dev/null || true)"
  if [ "$code" = "200" ]; then
    healthy=true
    grep -q '"status":"degraded"' /tmp/mmx-health.json 2>/dev/null \
      && warn "app de pé porém DEGRADADO (Redis?) — veja docker compose logs; upgrade segue."
    break
  fi
  sleep 3
done
rm -f /tmp/mmx-health.json

if [ "$healthy" = true ]; then
  log "Health OK. Upgrade para $NEW_VERSION concluído."
  if grep -q '^MEMORAX_VERSION=' .env; then
    sed -i.bak "s|^MEMORAX_VERSION=.*|MEMORAX_VERSION=$NEW_VERSION|" .env && rm -f .env.bak
  else
    printf 'MEMORAX_VERSION=%s\n' "$NEW_VERSION" >> .env
  fi
  exit 0
fi

# ── 8. Rollback ──────────────────────────────────────────────────────────────
warn "Health-gate FALHOU (~120s sem HTTP 200). Revertendo para $PREV_VERSION."
rollback_db
abort_to_prev "Upgrade abortado e revertido para $PREV_VERSION. Veja: docker compose logs web"
