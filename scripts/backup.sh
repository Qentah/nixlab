#!/usr/bin/env bash
# Sauvegarde chiffrée du volume Vaultwarden.
#   1. arrête vault-01 (la base sqlite doit être figée)
#   2. archive le répertoire du volume (dir driver : sous-dossier de
#      /var/lib/incus/storage-pools/default/<pool>/<volume>)
#   3. chiffre avec age (clé publique de l'hôte)
#   4. redémarre vault-01
# Conserv : 7 archives les plus récentes.
# Restauration : scripts/restore.sh <archive.tar.age>
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lab.env"

log() { printf '[backup] %s\n' "$*"; }
die() { printf '[backup] ERREUR : %s\n' "$*" >&2; exit 1; }

for c in incus tar age find; do
  command -v "$c" >/dev/null 2>&1 || die "commande « $c » introuvable"
done

mkdir -p "$BACKUP_DIR"

# Clé publique age (pour chiffrer vers nous-mêmes).
[ -f "$AGE_KEYFILE" ] || die "clé age absente : $AGE_KEYFILE"
AGE_PUB="$(sed -n 's/^# public key: //p' "$AGE_KEYFILE" | head -1)"
[ -n "$AGE_PUB" ] || die "clé publique age illisible dans $AGE_KEYFILE"

# Localisation du volume (driver « dir ») : chemin réel sur l'hôte.
log "localise le volume $VOLUME_NAME…"
VOL_PARENT="$(sudo find /var/lib/incus/storage-pools -maxdepth 4 -type d -name "$VOLUME_NAME" 2>/dev/null | head -1)"
[ -n "$VOL_PARENT" ] || die "volume $VOLUME_NAME introuvable dans les storage-pools"
VOLPATH="$(dirname "$VOL_PARENT")"
log "volume : $VOL_PARENT"

log "arrêt de $VAULT_INSTANCE…"
incus stop "$VAULT_INSTANCE"

TS="$(date +%Y%m%d-%H%M%S)"
ARCHIVE="$BACKUP_DIR/vaultwarden-$TS.tar.age"

log "archive + chiffrement (age)…"
( cd "$VOLPATH" && sudo tar -cf - "$(basename "$VOL_PARENT")" ) \
  | age --encrypt -r "$AGE_PUB" > "$ARCHIVE"

log "redémarrage de $VAULT_INSTANCE…"
incus start "$VAULT_INSTANCE"

chmod 600 "$ARCHIVE"
log "archive : $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1))"

# --- Rétention : 7 plus récentes ---
log "rétention : conservation des 7 archives les plus récentes…"
ls -1t "$BACKUP_DIR"/vaultwarden-*.tar.age 2>/dev/null | tail -n +8 | while read -r old; do
  rm -f "$old" && log "supprimée : $old"
done

log "sauvegarde terminée."
