#!/usr/bin/env bash
# Restauration d'une archive Vaultwarden sauvegardée par backup.sh.
#   Usage : scripts/restore.sh <archive.tar.age>
#
# ⚠ DESTRUCTIF : remplace le contenu actuel du volume par celui de l'archive.
#
#   1. vérifie que l'archive se déchiffre et se liste avant toute suppression
#   2. arrête vault-01
#   3. vide le volume
#   4. dépresse + extrait l'archive dans le volume
#   5. redémarre et vérifie /alive
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lab.env"

LOG_PREFIX="restore"
# Helpers partagés (log, die, require_cmd, wait_instance, volume_path…) : lib.sh.
. "${_SCRIPTS_DIR}/lib.sh"

ARCHIVE="${1:-}"
[ -n "$ARCHIVE" ] || die "usage : scripts/restore.sh <archive.tar.age>"
[ -f "$ARCHIVE" ] || die "archive introuvable : $ARCHIVE"
[ -f "$AGE_KEYFILE" ] || die "clé age absente : $AGE_KEYFILE"

require_cmd incus
require_cmd tar
require_cmd age

# --- Vérification AVANT toute action destructive ---
log "vérifie le déchiffrement et le contenu de l'archive…"
age --decrypt -i "$AGE_KEYFILE" "$ARCHIVE" | tar -tf - >/dev/null \
  || die "archive corrompue ou clé incorrecte — aucune modification effectuée"
log "archive valide."

# Localisation du volume (helper partagé ; meurt si introuvable).
volume_path
log "volume : $VOL_PARENT"

log "arrêt de $VAULT_INSTANCE…"
incus stop "$VAULT_INSTANCE" || true

log "⚠ vidage du volume $VOLPATH (destructif)…"
sudo rm -rf "${VOLPATH:?}/$(basename "$VOL_PARENT")"

log "extraction de l'archive dans le volume…"
age --decrypt -i "$AGE_KEYFILE" "$ARCHIVE" \
  | ( cd "$VOLPATH" && sudo tar -xf - )

log "redémarrage de $VAULT_INSTANCE…"
incus start "$VAULT_INSTANCE"

# Attente du retour en vie (helper partagé, sonde instance_ready).
wait_instance "$VAULT_INSTANCE" 120

log "vérifie /alive…"
incus exec "$VAULT_INSTANCE" -- curl -fsS --max-time 10 "http://127.0.0.1:$VAULTWARDEN_PORT/alive" \
  && log "Vaultwarden répond (OK)" \
  || die "Vaultwarden ne répond pas après restauration"

log "restauration terminée."
