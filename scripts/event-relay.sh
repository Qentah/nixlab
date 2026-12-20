#!/usr/bin/env bash
# Relais d'événements NixLab : archiveur du journal d'événements.
#
# - lecture/écriture du seul dossier events (inbox/ → archive/ ou dead-letter/) ;
# - aucun accès réseau, aucun secret, aucun accès au journal systemd ;
# - tous les faits valides sont archivés (y compris unit.failed) : la
#   notification Telegram est désormais du ressort de l'assistant IA
#   (scripts/assistant.sh, instance assistant-01), qui lit l'archive montée en
#   lecture seule et applique la politique (avertissements/erreurs, cooldown) ;
# - les JSON invalides partent en dead-letter/.
#
# Deux modes d'exécution :
#   - dépôt : `bash scripts/event-relay.sh` (source lab.env + lib.sh) ;
#   - paquet Nix `nixlab-event-relay` (hosts/homelab-01/events.nix).
set -euo pipefail

LOG_PREFIX="${LOG_PREFIX:-event-relay}"

if [ "${NIXLAB_EVENT_RELAY_PACKAGED:-0}" != "1" ]; then
  _relay_scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # shellcheck source=/dev/null
  . "${_relay_scripts_dir}/lab.env"
  # shellcheck source=/dev/null
  . "${_SCRIPTS_DIR}/lib.sh"
  unset _relay_scripts_dir
fi

_NIXLAB_EVENTS_DIR="${NIXLAB_EVENTS_DIR:-${EVENTS_DIR:-}}"
[ -n "$_NIXLAB_EVENTS_DIR" ] || die "répertoire d'événements non défini (EVENTS_DIR / NIXLAB_EVENTS_DIR)"
_RELAY_INBOX="${_NIXLAB_EVENTS_DIR}/inbox"
_RELAY_ARCHIVE="${_NIXLAB_EVENTS_DIR}/archive"
_RELAY_DEAD="${_NIXLAB_EVENTS_DIR}/dead-letter"
_RELAY_POLL_SECONDS="${NIXLAB_EVENT_RELAY_POLL_SECONDS:-2}"
_RELAY_PRUNE_SECONDS="${NIXLAB_EVENT_RELAY_PRUNE_SECONDS:-3600}"
_RELAY_LAST_PRUNE=0

usage() {
  cat <<'USAGE'
Usage : nixlab-event-relay

Service longue durée : archive les événements publiés dans <EVENTS_DIR>/inbox/
vers <EVENTS_DIR>/archive/AAAA/MM/ (les événements invalides partent en
dead-letter/). Les notifications Telegram sont assurées par l'assistant
(instance assistant-01), qui lit l'archive en lecture seule. Sans argument.
USAGE
}

_relay_require_tools() {
  local tool
  for tool in awk basename chmod date find jq mkdir mv sleep; do
    require_cmd "$tool"
  done
  case "$_RELAY_POLL_SECONDS" in ''|*[!0-9]*) die "intervalle de polling invalide" ;; esac
  case "$_RELAY_PRUNE_SECONDS" in ''|*[!0-9]*) die "intervalle de purge invalide" ;; esac
  case "${EVENT_ARCHIVE_DAYS:-}" in
    ''|0|*[!0-9]*) die "EVENT_ARCHIVE_DAYS invalide : « ${EVENT_ARCHIVE_DAYS:-} »" ;;
  esac
}

_relay_mkdir_archive() { # <AAAA> <MM>
  local year_dir="$_RELAY_ARCHIVE/$1" dir="$_RELAY_ARCHIVE/$1/$2"
  mkdir -p -- "$dir" || die "impossible de créer le dossier d'archive $dir"
  # 2775 (setgid, groupe nixlab-events) : le conteneur assistant lit l'archive
  # avec un UID décalé. Le service relais utilise UMask=0002 pour que ses
  # créations naissent déjà en 2775 ; le chmod reste best effort pour un
  # dossier préexistant créé par un autre DynamicUser (UID différent).
  chmod 2775 -- "$year_dir" "$dir" 2>/dev/null || true
}

_relay_archive_event() { # <fichier> <année> <mois>
  local file="$1" year="$2" month="$3" name
  name="$(basename -- "$file")"
  _relay_mkdir_archive "$year" "$month"
  mv -f -- "$file" "$_RELAY_ARCHIVE/$year/$month/$name" \
    || die "impossible d'archiver l'événement $name"
  log "événement archivé : archive/$year/$month/$name"
}

_relay_dead_letter() { # <fichier> <raison>
  local file="$1" reason="$2" name
  name="$(basename -- "$file")"
  mkdir -p -- "$_RELAY_DEAD" || die "impossible de créer le dossier dead-letter"
  mv -f -- "$file" "$_RELAY_DEAD/$name" || die "impossible de déplacer l'événement invalide $name"
  log_warn "événement invalide $name mis en dead-letter : $reason"
}

# Traite un fichier d'événement : archive si le JSON et les champs de base sont
# valides, sinon dead-letter. Ne bloque jamais la file.
_relay_handle_event() { # <fichier>
  local file="$1" kind source ts year month
  if ! jq -e 'type == "object" and .schema == 1
      and (.kind | type == "string" and length > 0)
      and (.source | type == "string" and length > 0)' "$file" >/dev/null 2>&1; then
    _relay_dead_letter "$file" "structure JSON/schema invalide"
    return 0
  fi
  kind="$(jq -r '.kind' "$file")"
  source="$(jq -r '.source' "$file")"
  ts="$(jq -r '.ts // empty' "$file")"
  if ! [[ "$ts" =~ ^[0-9]+$ ]]; then
    ts="$(date +%s)"
  fi
  year="$(date -d "@$ts" +%Y)"
  month="$(date -d "@$ts" +%m)"
  log "fait $kind ($source) archivé (notification éventuelle par l'assistant)"
  _relay_archive_event "$file" "$year" "$month"
  return 0
}

_relay_prune_archive() {
  local now
  now="$(date +%s)"
  if [ "${_RELAY_LAST_PRUNE:-0}" -gt 0 ] && [ $((now - _RELAY_LAST_PRUNE)) -lt "$_RELAY_PRUNE_SECONDS" ]; then
    return 0
  fi
  find "$_RELAY_ARCHIVE" -type f -name '*.json' -mtime "+${EVENT_ARCHIVE_DAYS}" -delete 2>/dev/null || true
  find "$_RELAY_ARCHIVE" -mindepth 1 -type d -empty -delete 2>/dev/null || true
  _RELAY_LAST_PRUNE="$now"
}

nixlab_event_relay_main() {
  if [ "$#" -gt 0 ]; then
    case "$1" in
      -h|--help|help) usage; return 0 ;;
      *) usage >&2; die "aucun argument attendu" ;;
    esac
  fi
  _relay_require_tools
  mkdir -p -- "$_RELAY_INBOX" "$_RELAY_ARCHIVE" "$_RELAY_DEAD" \
    || die "impossible de préparer le dossier d'événements $_NIXLAB_EVENTS_DIR"
  _RELAY_LAST_PRUNE=0
  _relay_prune_archive
  log "relais démarré : $_RELAY_INBOX → archive (rétention ${EVENT_ARCHIVE_DAYS} j), notifications par l'assistant"

  local file
  while true; do
    for file in "$_RELAY_INBOX"/*.json; do
      [ -e "$file" ] || break
      _relay_handle_event "$file"
    done
    _relay_prune_archive
    sleep "$_RELAY_POLL_SECONDS"
  done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  nixlab_event_relay_main "$@"
fi
