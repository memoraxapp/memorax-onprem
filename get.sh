#!/usr/bin/env bash
#
# Instalador de UMA LINHA do Memorax on-premise. Baixa o bundle público e chama o install.sh.
#
#   curl -fsSL https://memoraxapp.com.br/get-onprem.sh | EXTERNAL_URL=https://memorax.suaempresa.com.br bash
#
# (ou aponte MEMORAX_VERSION=vX.Y.Z para fixar a versão; default = latest.)
#
# Não faz nada de mágico: faz git clone (ou baixa o tarball) do repo público memoraxapp/memorax-onprem
# num diretório ./memorax-onprem e roda o install.sh de lá. Você fica com o bundle no disco para operar
# depois (upgrade, diagnose, editar .env).
set -euo pipefail

REPO="https://github.com/memoraxapp/memorax-onprem.git"
TARBALL="https://github.com/memoraxapp/memorax-onprem/archive/refs/heads/main.tar.gz"
DIR="${MEMORAX_DIR:-memorax-onprem}"

say() { printf '\033[1;36m[get]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[get] %s\033[0m\n' "$*" >&2; exit 1; }

command -v docker >/dev/null 2>&1 || die "Docker não encontrado. Instale o Docker Engine + Compose v2 antes."

if [ -e "$DIR" ]; then
  die "'$DIR' já existe. Entre nele e rode ./install.sh (ou ./upgrade.sh), ou remova/renomeie e tente de novo."
fi

if command -v git >/dev/null 2>&1; then
  say "Clonando o bundle em ./$DIR …"
  git clone --depth 1 "$REPO" "$DIR"
else
  command -v curl >/dev/null 2>&1 || die "Preciso de git OU curl para baixar o bundle."
  say "git ausente — baixando o tarball em ./$DIR …"
  mkdir -p "$DIR"
  curl -fsSL "$TARBALL" | tar -xz -C "$DIR" --strip-components=1
fi

cd "$DIR"
say "Rodando o instalador…"
exec ./install.sh
