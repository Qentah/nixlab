#!/usr/bin/env bash
# Relais d'événements NixLab : détecte les faits publiés dans le dossier
# d'événements, applique la politique de notification, puis sollicite le
# service d'envoi Telegram par son socket UNIX (systemd socket activation).
#
# - lecture seule du dossier events (inbox/ → archive/ ou dead-letter/) ;
# - aucun accès réseau, aucun secret, aucun accès au journal systemd ;
# - cooldown persistant par unité source pour les événements unit.failed ;
# - les autres faits (health.ok, watchdog.ok, publication manuelle) sont
#   archivés sans notification, pour le futur consommateur d'analyse.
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
_RELAY_STATE_FILE="${NIXLAB_EVENT_RELAY_STATE_FILE:-/var/lib/nixlab-event-relay/relay-state.env}"
_RELAY_SOCKET="${NIXLAB_NOTIFY_SOCKET:-/run/nixlab-notify.sock}"
_RELAY_POLL_SECONDS="${NIXLAB_EVENT_RELAY_POLL_SECONDS:-2}"
_RELAY_RETRY_SECONDS="${NIXLAB_EVENT_RELAY_RETRY_SECONDS:-15}"
_RELAY_PRUNE_SECONDS="${NIXLAB_EVENT_RELAY_PRUNE_SECONDS:-3600}"

usage() {
  cat <<'USAGE'
Usage : nixlab-event-relay

Service longue durée : surveille <EVENTS_DIR>/inbox/ et transmet les
événements à notifier à nixlab-notify via son socket UNIX. Sans argument.
USAGE
}

_relay_require_tools() {
  local tool
  for tool in awk basename chmod date find jq mkdir mktemp mv sleep socat timeout tr; do
    require_cmd "$tool"
  done
  case "$_RELAY_POLL_SECONDS" in ''|*[!0-9]*) die "intervalle de polling invalide" ;; esac
  case "$_RELAY_RETRY_SECONDS" in ''|*[!0-9]*) die "délai de nouvel essai invalide" ;; esac
  case "${NOTIFY_COOLDOWN_SECONDS:-}" in
    ''|*[!0-9]*) die "NOTIFY_COOLDOWN_SECONDS invalide : « ${NOTIFY_COOLDOWN_SECONDS:-} »" ;;
  esac
  case "${EVENT_ARCHIVE_DAYS:-}" in
    ''|0|*[!0-9]*) die "EVENT_ARCHIVE_DAYS invalide : « ${EVENT_ARCHIVE_DAYS:-} »" ;;
  esac
}

_relay_state_key() { # <source> → LAST_SENT_<SOURCE_NORMALISÉE>
  printf 'LAST_SENT_%s' "$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '_' | tr '[:lower:]' '[:upper:]')"
}

_relay_state_get() { # <clé>
  local key="$1" value="0"
  if [ -r "$_RELAY_STATE_FILE" ]; then
    value="$(awk -F= -v k="$key" '$1 == k { print $2; exit }' "$_RELAY_STATE_FILE" 2>/dev/null || true)"
  fi
  case "$value" in ''|*[!0-9]*) value=0 ;; esac
  printf '%s' "$value"
}

_relay_state_set() { # <clé> <epoch>
  local key="$1" now="$2" file="$_RELAY_STATE_FILE" tmp
  mkdir -p -- "$(dirname -- "$file")" || die "impossible de créer le dossier d'état du relais"
  tmp="$(mktemp "${file}.tmp.XXXXXX")" || die "impossible de créer le fichier temporaire d'état du relais"
  chmod 0600 -- "$tmp" || { rm -f "$tmp"; die "impossible de régler les permissions de l'état du relais"; }
  {
    if [ -f "$file" ]; then
      awk -F= -v k="$key" '$1 != k' "$file" || { rm -f "$tmp"; die "impossible de lire l'état du relais"; }
    fi
    printf '%s=%s\n' "$key" "$now"
  } > "$tmp" || { rm -f "$tmp"; die "impossible d'écrire l'état du relais"; }
  mv -f -- "$tmp" "$file" || { rm -f "$tmp"; die "impossible d'actualiser l'état du relais"; }
}

_relay_mkdir_archive() { # <AAAA> <MM>
  local dir="$_RELAY_ARCHIVE/$1/$2"
  mkdir -p -- "$dir" || die "impossible de créer le dossier d'archive $dir"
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

# Sollicite le service d'envoi via le socket UNIX. Succès uniquement si le
# service répond « OK » en dernière ligne de stdout (ses journaux partent sur
# stderr, vers le journal systemd).
_relay_notify() { # <fichier événement>
  local file="$1" out rc=0 last
  out="$(timeout 90 socat - "UNIX-CONNECT:${_RELAY_SOCKET}" < "$file" 2>/dev/null)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    log_warn "service de notification injoignable (socat code $rc, socket $_RELAY_SOCKET) : événement conservé pour nouvel essai"
    return 1
  fi
  last="$(printf '%s\n' "$out" | awk 'NF { l=$0 } END { print l }')"
  if [ "$last" != "OK" ]; then
    log_warn "envoi refusé ou en échec (réponse « ${last:-vide} ») : événement conservé pour nouvel essai"
    return 1
  fi
  return 0
}

# Traite un fichier d'événement. Retourne 1 seulement si l'envoi a échoué
# (le fichier reste alors dans inbox/ pour un nouvel essai) ; les événements
# invalides partent en dead-letter et ne bloquent pas la file.
_relay_handle_event() { # <fichier>
  local file="$1" kind source id ts key now last elapsed year month
  if ! jq -e 'type == "object" and .schema == 1
      and (.kind | type == "string" and length > 0)
      and (.source | type == "string" and length > 0)' "$file" >/dev/null 2>&1; then
    _relay_dead_letter "$file" "structure JSON/schema invalide"
    return 0
  fi
  kind="$(jq -r '.kind' "$file")"
  source="$(jq -r '.source' "$file")"
  id="$(jq -r '.id // empty' "$file")"
  ts="$(jq -r '.ts // empty' "$file")"
  if ! [[ "$ts" =~ ^[0-9]+$ ]]; then
    ts="$(date +%s)"
  fi
  year="$(date -d "@$ts" +%Y)"
  month="$(date -d "@$ts" +%m)"

  case "$kind" in
    unit.failed)
      now="$(date +%s)"
      key="$(_relay_state_key "$source")"
      last="$(_relay_state_get "$key")"
      if [ "$last" -gt 0 ]; then
        elapsed=$((now - last))
        if [ "$elapsed" -ge 0 ] && [ "$elapsed" -lt "$NOTIFY_COOLDOWN_SECONDS" ]; then
          log "alerte $source déjà notifiée il y a ${elapsed}s (cooldown ${NOTIFY_COOLDOWN_SECONDS}s) : ignorée"
          _relay_archive_event "$file" "$year" "$month"
          return 0
        fi
      fi
      if ! _relay_notify "$file"; then
        return 1
      fi
      _relay_state_set "$key" "$now"
      log "alerte $source transmise au service de notification (id ${id:-inconnu}, cooldown ${NOTIFY_COOLDOWN_SECONDS}s)"
      _relay_archive_event "$file" "$year" "$month"
      ;;
    *)
      # Fait silencieux (santé OK, watchdog OK, publication manuelle) :
      # conservé dans l'archive, sans réveiller le service d'envoi.
      log "fait $kind ($source) archivé sans notification"
      _relay_archive_event "$file" "$year" "$month"
      ;;
  esac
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
  log "relais démarré : $_RELAY_INBOX → notification via $_RELAY_SOCKET (archive ${EVENT_ARCHIVE_DAYS} j)"

  local file rc
  while true; do
    for file in "$_RELAY_INBOX"/*.json; do
      [ -e "$file" ] || break
      rc=0
      _relay_handle_event "$file" || rc=$?
      if [ "$rc" -ne 0 ]; then
        sleep "$_RELAY_RETRY_SECONDS"
        break
      fi
    done
    _relay_prune_archive
    sleep "$_RELAY_POLL_SECONDS"
  done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  nixlab_event_relay_main "$@"
fi
