#!/usr/bin/env bash
# Amorçage idempotent de l hôte homelab-01 : active les fonctionnalités Nix
# expérimentales, génère les clés SSH et age manquantes.
# À lancer sur l hôte lui-même après avoir copié le repo (scripts/build-image.sh
# et deploy.sh s en servent ensuite).
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lab.env"

LOG_PREFIX="bootstrap"
# Helpers partagés (log, die, age_pub…) : scripts/lib.sh.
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

# --- 3. Clé age pour SOPS ---
mkdir -p "$(dirname "$AGE_KEYFILE")"
if [ ! -f "$AGE_KEYFILE" ]; then
  log "génération d une clé age (via nix shell)…"
  nix shell "nixpkgs#age" -c age-keygen -o "$AGE_KEYFILE"
  PUB="$(age_pub)"
  log "clé age publique : $PUB"
  log "⚠ si cette clé diffère de celle de .sops.yaml (racine du repo), mettez la à jour"
else
  log "clé age déjà présente ($AGE_KEYFILE)"
  PUB="$(age_pub)"
  EXPECTED="$(sed -n 's/^[[:space:]]*age:[[:space:]]*//p' "$REPO_DIR/.sops.yaml" | head -1)"
  [ -n "$EXPECTED" ] || die "aucune clé age trouvée dans .sops.yaml"
  if [ "$PUB" != "$EXPECTED" ]; then
    log "⚠ clé age locale ($PUB) ≠ clé attendue par .sops.yaml ($EXPECTED)"
  fi
fi

log "terminé."
