#!/usr/bin/env bash
# Sauvegarde « hot » incrémentale de Vaultwarden vers la Freebox (SMB3).
#   - Aucun arrêt de vault-01 : snapshot SQLite via l'API online backup
#     (cohérent même pendant les écritures, gère le WAL).
#   - Attachments / sends / config : fichiers immuables, copie incrémentale.
#   - Push rclone vers un répertoire daté (historique 7 jours).
#   - Rétention : suppression des répertoires plus vieux que N jours.
# Restauration : copier le répertoire daté sur un vault-01 arrêté, puis
# redémarrer.
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lab.env"

LOG_PREFIX="backup-hot"
. "${_SCRIPTS_DIR}/lib.sh"

require_cmd incus
require_cmd rclone
require_cmd sqlite3

RCLONE_CONF="${RCLONE_CONF:-/etc/nixlab/rclone.conf}"
[ -f "$RCLONE_CONF" ] || die "rclone.conf absent : $RCLONE_CONF"

STAGING="$(mktemp -d /var/tmp/nixlab-hot.XXXXXX)"
trap 'rm -rf "$STAGING"' EXIT

TS="$(date +%Y%m%d-%H%M%S)"
REMOTE_DIR="${BACKUP_FREEBOX_REMOTE}:${BACKUP_FREEBOX_PATH}/${TS}"

log "snapshot SQLite (online backup) dans $VAULT_INSTANCE…"
incus exec "$VAULT_INSTANCE" -- mkdir -p /tmp/vw-backup
incus exec "$VAULT_INSTANCE" -- rm -f /tmp/vw-backup/db.sqlite3
incus exec "$VAULT_INSTANCE" -- \
  sqlite3 /var/lib/vaultwarden/db.sqlite3 \
  ".backup '/tmp/vw-backup/db.sqlite3'"

log "récupération du snapshot + données immuables…"
incus file pull "$VAULT_INSTANCE/tmp/vw-backup/db.sqlite3" "$STAGING/db.sqlite3"
# Attachments et sends : fichiers immuables, copie récursive.
for sub in attachments sends; do
  if incus exec "$VAULT_INSTANCE" -- test -d "/var/lib/vaultwarden/$sub" 2>/dev/null; then
    mkdir -p "$STAGING/$sub"
    # incus file pull récursif n'existe pas : on passe par tar dans le conteneur.
    incus exec "$VAULT_INSTANCE" -- tar -C /var/lib/vaultwarden -cf - "$sub" \
      | tar -C "$STAGING" -xf -
  fi
done
# config.json (si présent)
if incus exec "$VAULT_INSTANCE" -- test -f /var/lib/vaultwarden/config.json 2>/dev/null; then
  incus file pull "$VAULT_INSTANCE/var/lib/vaultwarden/config.json" "$STAGING/config.json"
fi
# Clé RSA (indispensable pour la restauration)
if incus exec "$VAULT_INSTANCE" -- test -f /var/lib/vaultwarden/rsa_key.pem 2>/dev/null; then
  incus file pull "$VAULT_INSTANCE/var/lib/vaultwarden/rsa_key.pem" "$STAGING/rsa_key.pem"
fi

log "push rclone vers $REMOTE_DIR …"
rclone --config "$RCLONE_CONF" copy "$STAGING" "$REMOTE_DIR" \
  --transfers 4 --checkers 8 --stats 5s --progress

log "rétention : suppression des snapshots plus vieux que ${BACKUP_FREEBOX_RETENTION_DAYS} jours…"
rclone --config "$RCLONE_CONF" delete "${BACKUP_FREEBOX_REMOTE}:${BACKUP_FREEBOX_PATH}" \
  --min-age "${BACKUP_FREEBOX_RETENTION_DAYS}d" --rmdirs --stats 5s 2>/dev/null || true

log "sauvegarde hot terminée : $REMOTE_DIR"