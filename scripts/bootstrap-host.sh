#!/usr/bin/env bash
# Amorçage idempotent de l hôte homelab-01 : active les fonctionnalités Nix
# expérimentales et génère les clés SSH manquantes.
# À lancer sur l hôte lui-même après avoir copié le repo (scripts/build-image.sh
# et deploy.sh s en servent ensuite).
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lab.env"

LOG_PREFIX="bootstrap"
# Helpers partagés (log, die…) : scripts/lib.sh.
. "${_SCRIPTS_DIR}/lib.sh"

# --- 1. Fonctionnalités Nix (fichier utilisateur, sans toucher au système) ---
mkdir -p "$HOME/.config/nix"
if ! grep -q 'experimental-features' "$HOME/.config/nix/nix.conf" 2>/dev/null; then
  echo 'experimental-features = nix-command flakes' >> "$HOME/.config/nix/nix.conf"
  log "activé experimental-features dans ~/.config/nix/nix.conf"
else
  log "experimental-features déjà aktif (~/.config/nix/nix.conf)"
fi

# --- 2. Clé SSH hôte → conteneurs ---
if [ ! -f "$NIXLAB_CONTAINER_SSH_KEY_FILE" ]; then
  mkdir -p "$(dirname "$NIXLAB_CONTAINER_SSH_KEY_FILE")"
  ssh-keygen -t ed25519 -N '' -C "admin@homelab-01-containers" -f "$NIXLAB_CONTAINER_SSH_KEY_FILE"
  log "clé SSH conteneurs générée"
else
  log "clé SSH conteneurs déjà présente"
fi

[ -r "$NIXLAB_CONTAINER_SSH_PUBLIC_KEY_FILE" ] \
  || die "clé publique SSH conteneurs absente : $NIXLAB_CONTAINER_SSH_PUBLIC_KEY_FILE"
[ -r "$NIXLAB_OPERATOR_PUBLIC_KEY_FILE" ] \
  || die "clé publique opérateur absente ($NIXLAB_OPERATOR_PUBLIC_KEY_FILE) : exécuter scripts/setup.ps1 depuis le poste de développement"
mkdir -p "$(dirname "$NIXLAB_AUTHORIZED_KEYS_FILE")"
cat "$NIXLAB_CONTAINER_SSH_PUBLIC_KEY_FILE" "$NIXLAB_OPERATOR_PUBLIC_KEY_FILE" \
  | sed 's/\r$//' \
  | awk '!seen[$0]++' > "$NIXLAB_AUTHORIZED_KEYS_FILE.tmp"
mv "$NIXLAB_AUTHORIZED_KEYS_FILE.tmp" "$NIXLAB_AUTHORIZED_KEYS_FILE"
chmod 644 "$NIXLAB_AUTHORIZED_KEYS_FILE"
log "clés publiques prêtes pour les conteneurs"

# --- 3. Configuration matérielle (UUID disque réel) ---
# hardware-configuration.nix est géré sur l'hôte dans
# /etc/nixos/hardware-configuration.nix et importé par chemin absolu depuis
# hosts/homelab-01/configuration.nix. Il n'est JAMAIS copié dans le dépôt :
# il dépend du disque réel, et un UUID figé provoquerait un initrd timeout au
# boot. Le générer ici uniquement s'il manque sur l'hôte.
if command -v nixos-generate-config >/dev/null 2>&1; then
  if [ ! -s /etc/nixos/hardware-configuration.nix ]; then
    sudo nixos-generate-config
    log "hardware-configuration.nix généré (/etc/nixos/)"
  fi
  if [ ! -s /etc/nixos/hardware-configuration.nix ]; then
    log_warn "hardware-configuration.nix toujours absent après nixos-generate-config (/etc/nixos/)"
  fi
else
  log_warn "nixos-generate-config absent : hardware-configuration.nix non régénéré"
fi

log "terminé."
