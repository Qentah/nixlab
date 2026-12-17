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
  || die "clé publique opérateur absente : exécuter scripts/provision-ssh.sh depuis le poste de développement"
mkdir -p "$(dirname "$NIXLAB_AUTHORIZED_KEYS_FILE")"
cat "$NIXLAB_CONTAINER_SSH_PUBLIC_KEY_FILE" "$NIXLAB_OPERATOR_PUBLIC_KEY_FILE" \
  | sed 's/\r$//' \
  | awk '!seen[$0]++' > "$NIXLAB_AUTHORIZED_KEYS_FILE.tmp"
mv "$NIXLAB_AUTHORIZED_KEYS_FILE.tmp" "$NIXLAB_AUTHORIZED_KEYS_FILE"
chmod 644 "$NIXLAB_AUTHORIZED_KEYS_FILE"
log "clés publiques prêtes pour les conteneurs"

# --- 3. Configuration matérielle (UUID disque réel) ---
# hardware-configuration.nix ne doit JAMAIS être commité avec un UUID figé :
# il est généré sur l'hôte pour correspondre au disque réel. Sans cette étape,
# le nixos-rebuild utilise un UUID stale → initrd timeout au boot.
if command -v nixos-generate-config >/dev/null 2>&1; then
  if [ ! -s /etc/nixos/hardware-configuration.nix ]; then
    sudo nixos-generate-config
    log "hardware-configuration.nix généré (/etc/nixos/)"
  fi
  # Toujours synchroniser la copie du dépôt avec la version générée sur l'hôte
  if [ -s /etc/nixos/hardware-configuration.nix ]; then
    sudo cp /etc/nixos/hardware-configuration.nix "$REPO_DIR/hosts/homelab-01/hardware-configuration.nix"
    sudo chown "$(id -u):$(id -g)" "$REPO_DIR/hosts/homelab-01/hardware-configuration.nix"
    log "hardware-configuration.nix synchronisé depuis /etc/nixos/"
  fi
else
  log_warn "nixos-generate-config absent : hardware-configuration.nix non régénéré"
fi

log "terminé."
