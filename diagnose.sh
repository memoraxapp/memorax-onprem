#!/usr/bin/env bash
#
# memorax diagnose — bundle de diagnóstico REDIGIDO (on-prem-observabilidade #137 / ADR 0018).
#
# Gera um arquivo LOCAL (diagnose-<ts>.txt) com: versões/status dos serviços, config SEM secrets,
# resultado do health e um trecho dos logs. NÃO faz upload — o cliente inspeciona e decide se e
# quando envia ao suporte. Back-channel sob controle do cliente.
#
# Uso:  ./diagnose.sh            # gera o bundle no diretório atual
set -euo pipefail
cd "$(dirname "$0")"

log()  { printf '\033[1;36m[diagnose]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[diagnose] %s\033[0m\n' "$*" >&2; exit 1; }

[ -f .env ] || die ".env não encontrado — rode do diretório da instalação (onde está o install.sh)."
command -v docker >/dev/null 2>&1 || die "Docker não encontrado."

envget() { grep "^$1=" .env | cut -d= -f2- | tail -1 || true; }
BUNDLED_PG=false
case "$(envget DATABASE_URL)" in *@postgres:*) BUNDLED_PG=true ;; esac
PROFILE_ARGS=""; [ "$BUNDLED_PG" = true ] && PROFILE_ARGS="--profile bundled"
COMPOSE="docker compose $PROFILE_ARGS"
WEB_PORT="$(envget WEB_PORT)"; WEB_PORT="${WEB_PORT:-3000}"
LOG_LINES="${MEMORAX_DIAGNOSE_LINES:-500}"   # trecho por serviço (teto)

# Allowlist de chaves NÃO-secretas (#137): REDIGE POR PADRÃO — só estas são reveladas; o resto
# (chaves de IA, senhas, ENCRYPTION_KEY, tokens, PATs, MEMORAX_LICENSE, …) vira <redacted>.
# NOTA: REDIS_URL NÃO entra na allowlist — Redis externo embute senha na URL (redis://:senha@host),
# então recebe a mesma máscara de userinfo do DATABASE_URL (host visível, senha mascarada).
SAFE=" MEMORAX_SELF_HOSTED EXTERNAL_URL MEMORAX_VERSION MEMORAX_BACKUP MEMORAX_UPDATE_CHECK MEMORAX_UPDATE_MANIFEST_URL EMBEDDING_MODEL EMAIL_TRANSPORT EMAIL_FROM AUTH_MAGIC_LINK_ENABLED AUTH_PASSWORD_ENABLED AUTH_BLOCK_DISPOSABLE S3_BUCKET S3_ENDPOINT S3_FORCE_PATH_STYLE AWS_REGION SMTP_HOST SMTP_PORT SMTP_SECURE POSTGRES_USER POSTGRES_DB WEB_PORT MINIO_PORT MINIO_CONSOLE_PORT NODE_ENV "
is_safe() { case "$SAFE" in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

redact_config() {
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|\#*) echo "$line"; continue ;; esac
    key="${line%%=*}"
    if [ "$key" = "DATABASE_URL" ] || [ "$key" = "REDIS_URL" ]; then
      # host/porta úteis; a senha do userinfo (://[user]:SENHA@) é mascarada. Regex cobre user vazio.
      echo "$line" | sed -E 's#(://[^:/@]*:)[^@]*@#\1***@#'
      continue
    fi
    if is_safe "$key"; then echo "$line"; else echo "$key=<redacted>"; fi
  done < .env
}

# Valores secretos do .env (chaves não-allowlisted, >=6 chars) — para apagar de QUALQUER seção do
# bundle (ex.: um segredo que tenha vazado nos logs). Um por linha.
secret_values() {
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|\#*) continue ;; esac
    key="${line%%=*}"; val="${line#*=}"
    [ "${#val}" -lt 6 ] && continue
    is_safe "$key" && continue
    printf '%s\n' "$val"
  done < .env
}

OUT="diagnose-$(date -u +%Y%m%dT%H%M%SZ).txt"

RAW="$(
  echo "===== Memorax diagnose ====="
  echo "gerado: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "versão em execução (MEMORAX_VERSION): $(envget MEMORAX_VERSION)"
  echo
  echo "===== Serviços (docker compose ps) ====="; $COMPOSE ps 2>&1 || true
  echo
  echo "===== Imagens ====="; $COMPOSE images 2>&1 || true
  echo
  echo "===== Config (.env — REDIGIDA) ====="; redact_config
  echo
  echo "===== Health (/api/healthz) ====="
  curl -s --max-time 8 "http://localhost:$WEB_PORT/api/healthz" 2>&1 || echo '(health indisponível)'
  echo; echo
  echo "===== Logs (últimas $LOG_LINES linhas por serviço) ====="
  $COMPOSE logs --tail "$LOG_LINES" --no-color 2>&1 || true
)"

# Passe final: apaga LITERALMENTE (via expansão do bash, sem regex/escaping de sed) qualquer valor
# secreto que tenha aparecido em qualquer seção — garante que nenhum segredo saia em claro.
while IFS= read -r secret; do
  [ -z "$secret" ] && continue
  RAW="${RAW//"$secret"/<redacted>}"
done < <(secret_values)

printf '%s\n' "$RAW" > "$OUT"

log "Bundle gerado: $OUT"
log "REDIGIDO (segredos removidos). REVISE antes de enviar — este comando NÃO faz upload."
