#!/usr/bin/env bash
# Provisionne la configuration SSH locale et la clé dédiée aux conteneurs sur l'hôte NixOS.
# À lancer explicitement depuis le poste de développement; ne déploie pas NixOS.
set -euo pipefail

_SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="${REPO_DIR:-$(dirname "$_SCRIPTS_DIR")}"
CONF="$REPO_DIR/.ssh/connections.conf"

[ -r "$CONF" ] || { printf 'ERREUR : fichier absent : %s\n' "$CONF" >&2; exit 1; }
. "$CONF"

: "${NIXLAB_SSH_HOST:?NIXLAB_SSH_HOST doit être défini dans .ssh/connections.conf}"
: "${NIXLAB_SSH_USER:=admin}"
: "${NIXLAB_SSH_PORT:=22}"
: "${NIXLAB_SSH_IDENTITY_FILE:?NIXLAB_SSH_IDENTITY_FILE doit désigner la clé privée poste → hôte}"
: "${NIXLAB_SSH_PUBLIC_KEY_FILE:?NIXLAB_SSH_PUBLIC_KEY_FILE doit désigner la clé publique locale}"
: "${NIXLAB_OPERATOR_PUBLIC_KEY_FILE:?NIXLAB_OPERATOR_PUBLIC_KEY_FILE doit désigner le chemin distant de la clé publique}"

[ -r "$NIXLAB_SSH_IDENTITY_FILE" ] || { printf 'ERREUR : clé privée poste → hôte absente : %s\n' "$NIXLAB_SSH_IDENTITY_FILE" >&2; exit 1; }
[ -r "$NIXLAB_SSH_PUBLIC_KEY_FILE" ] || { printf 'ERREUR : clé publique poste absente : %s\n' "$NIXLAB_SSH_PUBLIC_KEY_FILE" >&2; exit 1; }

remote="$NIXLAB_SSH_USER@$NIXLAB_SSH_HOST"
pub_name="$(basename "$NIXLAB_SSH_PUBLIC_KEY_FILE")"
CONF_NAME="$(basename "$CONF")"
remote_pub_name="$(basename "$NIXLAB_OPERATOR_PUBLIC_KEY_FILE")"
remote_dir="${NIXLAB_REMOTE_REPO_DIR:-/home/$NIXLAB_SSH_USER/nixlab}"
remote_key_dir="$(dirname "$NIXLAB_OPERATOR_PUBLIC_KEY_FILE")"

ssh -i "$NIXLAB_SSH_IDENTITY_FILE" -p "$NIXLAB_SSH_PORT" "$remote" \
  "test -d '$remote_dir/.git' && mkdir -p '$remote_dir/.ssh' '$remote_key_dir' && chmod 700 '$remote_dir/.ssh' '$remote_key_dir'" \
  || { printf 'ERREUR : clone Git absent à %s; le créer ou définir NIXLAB_REMOTE_REPO_DIR.\n' "$remote_dir" >&2; exit 1; }
scp -i "$NIXLAB_SSH_IDENTITY_FILE" -P "$NIXLAB_SSH_PORT" \
  "$CONF" "$NIXLAB_SSH_PUBLIC_KEY_FILE" \
  "$remote:$remote_dir/.ssh/"
ssh -i "$NIXLAB_SSH_IDENTITY_FILE" -p "$NIXLAB_SSH_PORT" "$remote" \
  "test -d '$(dirname "$NIXLAB_OPERATOR_PUBLIC_KEY_FILE")' || mkdir -p '$(dirname "$NIXLAB_OPERATOR_PUBLIC_KEY_FILE")'; cp '$remote_dir/.ssh/$pub_name' '$NIXLAB_OPERATOR_PUBLIC_KEY_FILE'; mkdir -p ~/.config/nixlab && chmod 700 ~/.config/nixlab && install -m 644 '$NIXLAB_OPERATOR_PUBLIC_KEY_FILE' ~/.config/nixlab/backup-recipient.pub; mv '$remote_dir/.ssh/$CONF_NAME' '$remote_dir/.ssh/connections.conf' && chmod 600 '$remote_dir/.ssh/connections.conf' && chmod 644 '$remote_dir/.ssh/$pub_name' '$NIXLAB_OPERATOR_PUBLIC_KEY_FILE'"
printf 'Configuration SSH et clé publique opérateur provisionnées dans le clone sur %s (%s).\n' "$NIXLAB_SSH_HOST" "$remote_pub_name"
