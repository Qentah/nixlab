#!/usr/bin/env bash
# Construit l image NixOS de base (conteneur nixlab-base) et l importe dans
# Incus sous l alias « nixlab-nixos ».
#
# Mécanique :
#   1. nix build .#nixosConfigurations.nixlab-base.config.system.build.tarball
#      -> dossier « tarball/ » contenant nixos-lxc-image-x86_64-linux.tar.xz
#      (archive racine + /sbin/init pointant vers le toplevel embarqué)
#   2. incus image import <dir> --alias nixlab-nixos
#      Le format attendu par Incus est un répertoire « décomposé » :
#      metadata.yaml + rootfs.tar.xz. On mappe donc l archive NixOS en
#      rootfs.tar.xz avec un metadata.yaml minimal.
#   3. Export du NAR de référence des chemins du store (.store-reg.nar) :
#      il sera poussé dans /nix-path-registration de chaque instance AVANT le
#      premier démarrage, pour que register-nix-paths charge la clôture.
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lab.env"

log() { printf '[build-image] %s\n' "$*"; }

cd "$REPO_DIR"

log "évaluation + construction de l image de base (peut prendre plusieurs minutes)…"
nix build --print-build-logs ".#nixosConfigurations.nixlab-base.config.system.build.tarball"

TARBALL_DIR="$(readlink -f result)"
TARBALL="$(find "$TARBALL_DIR" -maxdepth 1 -name '*.tar.xz' | head -1)"
[ -n "$TARBALL" ] || { echo "aucune archive tar.xz trouvée dans $TARBALL_DIR" >&2; exit 1; }
log "archive construite : $TARBALL"

# --- Export du NAR des chemins du store (pour /nix-path-registration) ---
BASE_TOPLLEVEL="$(nix eval --raw .#nixosConfigurations.nixlab-base.config.system.build.toplevel)"
log "toplevel de base : $BASE_TOPLLEVEL"
log "export du NAR de référence (certains chemins peuvent déjà être dans le store)…"
nix path-info -R "$BASE_TOPLLEVEL" > "$REPO_DIR/.store-reg-paths"
xargs -a "$REPO_DIR/.store-reg-paths" nix-store --export > "$REPO_DIR/.store-reg.nar"
rm -f "$REPO_DIR/.store-reg-paths"
log "NAR écrit : $REPO_DIR/.store-reg.nar ($(du -h "$REPO_DIR/.store-reg.nar" | cut -f1))"

# --- Montage du répertoire « décomposé » attendu par Incus ---
WORK="$REPO_DIR/.cache/image"
rm -rf "$WORK"
mkdir -p "$WORK"

log "crée le répertoire d import (metadata.yaml + rootfs.tar.xz)…"
ln -sfn "$TARBALL" "$WORK/rootfs.tar.xz"
cat > "$WORK/metadata.yaml" <<'YAML'
architecture: x86_64
creation_date: 1
properties:
  description: "Image NixOS de base du lab NixLab (conteneur nixlab-base)"
  os: "NixOS"
  "release": "26.11"
  name: "nixlab-base"
  variant: "NixOS"
YAML

# --- Suppression de l ancien alias puis import ---
if incus image list --format csv 2>/dev/null | grep -q "^$IMAGE_ALIAS,"; then
  log "suppression de l ancien alias $IMAGE_ALIAS…"
  FINGERPRINT=$(incus image list --format csv "$IMAGE_ALIAS" | head -1 | cut -d, -f1)
  incus image delete "$FINGERPRINT"
fi

log "import dans Incus (alias $IMAGE_ALIAS)…"
incus image import "$WORK" --alias "$IMAGE_ALIAS"

log "images disponibles :"
incus image list

log "terminé. Instance à créer ensuite : scripts/deploy.sh instances"
