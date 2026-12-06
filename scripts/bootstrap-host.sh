#!/usr/bin/env bash
# Amorçage idempotent de l hôte homelab-01 : active les fonctionnalités Nix
# expérimentales, génère les clés SSH et age manquantes.
# À lancer sur l hôte lui-même après avoir copié le repo (scripts/build-image.sh
# et deploy.sh s en servent ensuite).
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lab.env"

log() { printf '[bootstrap] %s\n' "$*"; }

# --- 1. Fonctionnalités Nix (fichier utilisateur, sans toucher au système) ---
mkdir -p "$HOME/.config/nix"
if ! grep -q 'experimental-features' "$HOME/.config/nix/nix.conf" 2>/dev/null; then
  echo 'experimental-features = nix-command flakes' >> "$HOME/.config/nix/nix.conf"
  log "activé experimental-features dans ~/.config/nix/nix.conf"
else
  log "experimental-features déjà aktif (~/.config/nix/nix.conf)"
fi

# --- 2. Clé SSH ed25519 (déjà présente sur l hôte actuel) ---
if [ ! -f "$HOME/.ssh/id_ed25519" ]; then
  ssh-keygen -t ed25519 -N '' -C "admin@homelab-01" -f "$HOME/.ssh/id_ed25519"
  log "clé SSH générée : $HOME/.ssh/id_ed25519.pub"
else
  log "clé SSH déjà présente"
fi

# --- 3. Clé age pour SOPS ---
mkdir -p "$(dirname "$AGE_KEYFILE")"
if [ ! -f "$AGE_KEYFILE" ]; then
  log "génération d une clé age (via nix shell)…"
  nix shell "nixpkgs#age" -c age-keygen -o "$AGE_KEYFILE"
  PUB=$(sed -n 's/^# public key: //p' "$AGE_KEYFILE" | head -1)
  log "clé age publique : $PUB"
  log "⚠ si cette clé diffère de celle de secrets/.sops.yaml, mettez la à jour"
else
  log "clé age déjà présente ($AGE_KEYFILE)"
  PUB=$(sed -n 's/^# public key: //p' "$AGE_KEYFILE" | head -1)
  EXPECTED="age1h4q8w3syxfmawz78s7rrft659zzqfx5awtren8a0290vrjqzfypqqqpgt5"
  if [ "$PUB" != "$EXPECTED" ]; then
    log "⚠ clé age locale ($PUB) ≠ clé attendue par .sops.yaml ($EXPECTED)"
  fi
fi

log "terminé."
