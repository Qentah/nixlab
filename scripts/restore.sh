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

log() { printf '[restore] %s\n' "$*"; }
die() { printf '[restore] ERREUR : %s\n' "$*" >&2; exit 1; }

ARCHIVE="${1:-}"
[ -n "$ARCHIVE" ] || die "usage : scripts/restore.sh <archive.tar.age>"
[ -f "$ARCHIVE" ] || die "archive introuvable : $ARCHIVE"
[ -f "$AGE_KEYFILE" ] || die "clé age absente : $AGE_KEYFILE"

for c in incus tar age; do
  command -v "$c" >/dev/null 2>&1 || die "commande « $c » introuvable"
done

# --- Vérification AVANT toute action destructive ---
log "vérifie le déchiffrement et le contenu de l'archive…"
age --decrypt -i "$AGE_KEYFILE" "$ARCHIVE" | tar -tf - >/dev/null \
  || die "archive corrompue ou clé incorrecte — aucune modification effectuée"
log "archive valide."

# Localisation du volume.
VOL_PARENT="$(sudo find /var/lib/incus/storage-pools -maxdepth 4 -type d -name "$VOLUME_NAME" 2>/dev/null | head -1)"
[ -n "$VOL_PARENT" ] || die "volume $VOLUME_NAME introuvable"
VOLPATH="$(dirname "$VOL_PARENT")"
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

log "attente du redémarrage…"
waited=0
until incus exec "$VAULT_INSTANCE" -- bash -c true >/dev/null 2>&1; do
  sleep 3; waited=$((waited+3))
  [ "$waited" -lt 120 ] || die "vault-01 ne répond pas après la restauration"
done

log "vérifie /alive…"
incus exec "$VAULT_INSTANCE" -- curl -fsS --max-time 10 "http://127.0.0.1:$VAULTWARDEN_PORT/alive" \
  && log "Vaultwarden répond (OK)" \
  || die "Vaultwarden ne répond pas après restauration"

log "restauration terminée."
