#!/usr/bin/env bash
# Envoi Telegram des événements NixLab (service de sortie, sans politique).
#
# Usage :
#   nixlab-notify             lit un événement JSON sur stdin (socket systemd)
#                             et envoie le message Telegram correspondant
#   nixlab-notify --test      envoie un message de test, sans état
#   nixlab-notify --help      aide
#
# Le relais (nixlab-event-relay) décide de ce qui est notifié et applique le
# cooldown ; ce service ne fait que rendre le fait en message HTML lisible et
# l'envoyer. Il ne lit ni le journal systemd ni l'état système.
#
# Le jeton et le chat_id sont lus dans /etc/nixlab/telegram.env (0600 root) ou,
# sous systemd, dans le fichier fourni par LoadCredential. Le jeton n'apparaît
# jamais dans les arguments de curl (URL transmise par --config sur stdin), ni
# dans les journaux.
#
# Deux modes d'exécution :
#   - dépôt : `bash scripts/notify.sh --test` ou `< event.json` (source lab.env
#     + lib.sh) ;
#   - paquet Nix `nixlab-notify` (hosts/homelab-01/notify.nix) : les constantes
#     sont injectées par le wrapper et lib.sh est sourcé avant ce fichier.
set -euo pipefail

LOG_PREFIX="${LOG_PREFIX:-notify}"

if [ "${NIXLAB_NOTIFY_PACKAGED:-0}" != "1" ]; then
  _notify_scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # shellcheck source=/dev/null
  . "${_notify_scripts_dir}/lab.env"
  # shellcheck source=/dev/null
  . "${_SCRIPTS_DIR}/lib.sh"
  unset _notify_scripts_dir
fi

_NIXLAB_NOTIFY_ENV_FILE="${NIXLAB_TELEGRAM_ENV_FILE:-/etc/nixlab/telegram.env}"

usage() {
  cat <<'USAGE'
Usage : nixlab-notify [--test | --help]  (ou un événement JSON sur stdin)

  (sans argument)  lit un événement JSON sur stdin (socket systemd) et envoie
                   le message Telegram correspondant ; imprime « OK » sur
                   stdout en cas de succès, « ERR » sinon
  --test           envoie un message de test
  --help, -h       affiche cette aide
USAGE
}

_notify_require_tools() {
  local tool
  for tool in cat cut date head jq mktemp rm stat tr; do
    require_cmd "$tool"
  done
}

# Lit et valide le fichier de configuration sans jamais afficher ses valeurs.
_notify_load_config() {
  local env_file="$_NIXLAB_NOTIFY_ENV_FILE"
  local mode line key value from_credential=0
  # Sous systemd, LoadCredential fournit une copie lisible par l'utilisateur
  # dynamique du service, sans donner accès au fichier /etc/nixlab.
  if [ -n "${CREDENTIALS_DIRECTORY:-}" ] && [ -r "${CREDENTIALS_DIRECTORY}/telegram.env" ]; then
    env_file="${CREDENTIALS_DIRECTORY}/telegram.env"
    from_credential=1
  fi
  [ -f "$env_file" ] || die "configuration Telegram absente ($env_file) : renseigner secrets/telegram.env et redéployer"
  [ -r "$env_file" ] || die "configuration Telegram illisible ($env_file)"
  mode="$(stat -c '%a' "$env_file")" || die "impossible de lire les permissions de $env_file"
  # systemd crée le fichier de LoadCredential en 0440 (lisible par le groupe
  # du service) : seuls les droits « autres » sont interdits sur cette copie.
  # Le fichier /etc/nixlab d'origine doit rester 0600/0400 (aucun bit groupe).
  if [ "$from_credential" -eq 1 ]; then
    if (( 8#$mode & 007 )); then
      die "permissions trop larges pour la copie du secret $env_file (reçu 0$mode)"
    fi
  elif (( 8#$mode & 077 )); then
    die "permissions trop larges pour $env_file (0600 attendu, reçu 0$mode)"
  fi

  TELEGRAM_BOT_TOKEN=""
  TELEGRAM_CHAT_ID=""
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in
      ''|'#'*) continue ;;
      *=*) ;;
      *) die "ligne invalide dans $env_file (format NOM=valeur attendu)" ;;
    esac
    key="${line%%=*}"
    value="${line#*=}"
    case "$key" in
      TELEGRAM_BOT_TOKEN) TELEGRAM_BOT_TOKEN="$value" ;;
      TELEGRAM_CHAT_ID) TELEGRAM_CHAT_ID="$value" ;;
      *) die "clé inconnue dans $env_file (seules TELEGRAM_BOT_TOKEN et TELEGRAM_CHAT_ID sont acceptées)" ;;
    esac
  done < "$env_file"

  [[ "$TELEGRAM_BOT_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] \
    || die "TELEGRAM_BOT_TOKEN invalide dans $env_file (format BotFather <id>:<secret> attendu)"
  [[ "$TELEGRAM_CHAT_ID" =~ ^-?[0-9]+$ ]] \
    || die "TELEGRAM_CHAT_ID invalide dans $env_file (identifiant numérique attendu)"
}

_notify_html_escape() { # _notify_html_escape <texte>
  local text="$1"
  # \& neutralise la substitution du motif par patsub_replacement (bash ≥ 5.2).
  text="${text//&/\&amp;}"
  text="${text//</\&lt;}"
  text="${text//>/\&gt;}"
  printf '%s' "$text"
}

_notify_unit_label() { # _notify_unit_label <unité> → libellé HTML lisible
  case "$1" in
    nixlab-health-simulation.service) printf '🩺 <b>Santé · contrôle léger</b> <i>(simulation)</i>' ;;
    nixlab-health-deep-simulation.service) printf '🔬 <b>Santé · contrôle approfondi</b> <i>(simulation)</i>' ;;
    nixlab-vault-snapshot-simulation.service) printf '💾 <b>Sauvegarde · snapshot local</b> <i>(simulation)</i>' ;;
    nixlab-vault-export-simulation.service) printf '☁️ <b>Sauvegarde · export hors site</b> <i>(simulation)</i>' ;;
    nixlab-health.service) printf '🩺 <b>Santé · contrôle léger</b>' ;;
    nixlab-health-deep.service) printf '🔬 <b>Santé · contrôle approfondi</b>' ;;
    nixlab-vault-snapshot.service) printf '💾 <b>Sauvegarde · snapshot local</b>' ;;
    nixlab-vault-export.service) printf '☁️ <b>Sauvegarde · export hors site</b>' ;;
    nixlab-schedule-watchdog.service) printf '🐕 <b>Surveillance · tâches planifiées</b>' ;;
    nixlab-health.timer) printf '⏰ <b>Minuterie · santé contrôle léger</b>' ;;
    nixlab-health-deep.timer) printf '⏰ <b>Minuterie · santé contrôle approfondi</b>' ;;
    nixlab-vault-snapshot.timer) printf '⏰ <b>Minuterie · snapshot local</b>' ;;
    nixlab-vault-export.timer) printf '⏰ <b>Minuterie · export hors site</b>' ;;
    nixlab-schedule-watchdog.timer) printf '⏰ <b>Minuterie · surveillance des tâches</b>' ;;
    nixlab-event-relay.service) printf '📡 <b>Journal · relais d’événements</b>' ;;
    nixlab-*-simulation.service) printf '🧪 <b>Simulation d’alerte</b>' ;;
    *) printf '🔔 <b>Unité systemd</b>' ;;
  esac
}

_notify_result_label() { # _notify_result_label <result> <statut> <unité>
  local result="$1" status="$2" unit="$3"
  case "$result" in
    exit-code)
      if [ "$status" = "2" ] && [[ "$unit" == nixlab-health* ]]; then
        printf '⚠️ Avertissement (code 2)'
      elif [ -n "$status" ] && [ "$status" != "0" ]; then
        printf '❌ Échec (code %s)' "$status"
      else
        printf '❌ Échec (code de sortie)'
      fi
      ;;
    signal) printf '🛑 Interrompu par un signal (%s)' "${status:-inconnu}" ;;
    timeout) printf '⏱️ Délai dépassé' ;;
    resources) printf '📉 Ressources insuffisantes' ;;
    dependency) printf '🧩 Dépendance en échec' ;;
    protocol) printf '🔌 Erreur de protocole' ;;
    watchdog) printf '🐕 Watchdog déclenché' ;;
    core-dump) printf '💥 Crash (core dump)' ;;
    *) printf '❌ Échec (%s)' "${result:-inconnu}" ;;
  esac
}

_notify_send_telegram() { # _notify_send_telegram <message>
  local message="$1" response_file err_file http_code="" curl_rc=0 url description=""
  require_cmd curl
  require_cmd jq
  require_cmd mktemp
  response_file="$(mktemp)" || die "impossible de créer le fichier de réponse Telegram"
  err_file="$(mktemp)" || { rm -f "$response_file"; die "impossible de créer le fichier d'erreur Telegram"; }
  url="https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage"
  # Le jeton reste dans le fichier de configuration passé sur un descripteur de
  # processus : il n'apparaît pas dans la ligne de commande de curl ni dans les
  # sorties (stderr de curl est ignoré, seul son code est journalisé).
  http_code="$(
    curl --silent --show-error --location \
      --connect-timeout 5 --max-time 15 \
      --retry 2 --retry-delay 2 --retry-connrefused \
      --output "$response_file" --write-out '%{http_code}' \
      --config <(printf 'url = "%s"\n' "$url") \
      --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
      --data-urlencode "parse_mode=HTML" \
      --data-urlencode "text=${message}" \
      2>"$err_file"
  )" || curl_rc=$?

  if [ "$curl_rc" -ne 0 ]; then
    rm -f "$response_file" "$err_file"
    log_warn "échec de l'envoi Telegram (curl code $curl_rc, HTTP ${http_code:-inconnu})"
    return 1
  fi
  if [[ "$http_code" =~ ^2[0-9][0-9]$ ]] && jq -e '.ok == true' "$response_file" >/dev/null 2>&1; then
    rm -f "$response_file" "$err_file"
    return 0
  fi
  if [ -s "$response_file" ]; then
    description="$(jq -r '.description // empty' "$response_file" 2>/dev/null | tr -d '\r\n' | tr -cd '[:print:]' | cut -c1-160 || true)"
  fi
  rm -f "$response_file" "$err_file"
  log_warn "Telegram a refusé l'alerte (HTTP ${http_code:-inconnu}${description:+, description : $description})"
  return 1
}

# Rend un événement unit.failed en message HTML. Les faits viennent
# exclusivement du JSON publié dans le journal d'événements.
_notify_render_event() { # <json> → texte du message sur stdout
  local event="$1" host unit result status trigger
  local host_html unit_html unit_label result_label icon title message detail_line
  host="$(jq -r '.host // "hote"' <<< "$event")"
  unit="$(jq -r '.source' <<< "$event")"
  host="${host:-hote}"
  [[ "$host" =~ ^[A-Za-z0-9_.-]{1,200}$ ]] || host="hote"
  [[ "$unit" =~ ^[A-Za-z0-9][A-Za-z0-9_.@:-]*$ ]] \
    || die "événement invalide (source systemd attendue)"
  [ "${#unit}" -le 200 ] || die "événement invalide (source trop longue)"

  result="$(jq -r '.result // ""' <<< "$event")"
  status="$(jq -r '.exec_status // ""' <<< "$event")"
  trigger="$(jq -r '.triggered_by // ""' <<< "$event")"
  host_html="$(_notify_html_escape "$host")"
  unit_html="$(_notify_html_escape "$unit")"
  unit_label="$(_notify_unit_label "$unit")"
  result_label="$(_notify_result_label "${result:-inconnu}" "${status:-}" "$unit")"
  icon="🚨"
  title="alerte"
  if [ "$result" = "exit-code" ] && [ "$status" = "2" ] && [[ "$unit" == nixlab-health* ]]; then
    icon="⚠️"
    title="avertissement"
  fi
  message="$(printf '%s <b>NixLab · %s</b> · %s\n\n%s\n%s · <code>%s</code>' \
    "$icon" "$title" "$host_html" "$unit_label" "$result_label" "$unit_html")"
  if [[ "$trigger" =~ ^[A-Za-z0-9][A-Za-z0-9_.@:-]{0,199}$ ]]; then
    message+=$'\n'"$(printf '⏰ Planification : <code>%s</code>' "$(_notify_html_escape "$trigger")")"
  fi
  if [[ "$unit" == *.timer ]]; then
    message+=$'\n\n💡 <b>Minuterie en échec : les exécutions planifiées peuvent ne plus être déclenchées.</b>'
  fi
  detail_line="$(jq -r '(.causes // []) | map(select(type == "string" and length > 0)) | .[:2] | .[]' <<< "$event")"
  if [ -n "$detail_line" ]; then
    message+=$'\n\n📝 <b>Détail</b>'
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      message+=$'\n'"$(printf '• %s' "$(_notify_html_escape "$line")")"
    done <<< "$detail_line"
  fi
  message+=$'\n\n'"$(printf '🕒 %s\n🔎 <code>journalctl -u %s -n 30</code>' \
    "$(date '+%d/%m/%Y à %H:%M:%S %Z')" "$unit_html")"
  printf '%s' "$message"
}

nixlab_notify_main() {
  local mode="" event="" message host
  if [ "$#" -gt 1 ]; then
    usage >&2
    return 2
  fi
  mode="${1:-}"
  case "$mode" in
    -h|--help|help) usage; return 0 ;;
    --test) ;;
    "") ;;
    *) usage >&2; die "argument inconnu : $mode" ;;
  esac

  _notify_require_tools
  _notify_load_config

  if [ "$mode" = "--test" ]; then
    host="$(cat /proc/sys/kernel/hostname 2>/dev/null | head -n 1 | tr -cd 'A-Za-z0-9_.-' || true)"
    host="${host:-hote}"
    message="$(printf '✅ <b>NixLab · test Telegram</b>\n\n👋 Les notifications d’alerte de <b>%s</b> sont opérationnelles.\n\n🕒 %s' \
      "$(_notify_html_escape "$host")" "$(date '+%d/%m/%Y à %H:%M:%S %Z')")"
    if ! _notify_send_telegram "$message"; then
      return 1
    fi
    log "message de test Telegram envoyé ($host)"
    return 0
  fi

  # Mode socket : l'événement arrive sur stdin. stdout ne porte que le
  # protocole « OK » / « ERR » lu par le relais ; les journaux vont sur stderr.
  event="$(cat)" || die "impossible de lire l'événement sur stdin"
  [ -n "$event" ] || die "événement vide sur stdin"
  if ! jq -e 'type == "object" and .schema == 1 and .kind == "unit.failed"
      and (.source | type == "string" and length > 0)' <<< "$event" >/dev/null 2>&1; then
    log_warn "événement refusé : JSON/schema invalide ou kind non notifiable"
    printf 'ERR\n'
    return 1
  fi
  message="$(_notify_render_event "$event")" || { printf 'ERR\n'; return 1; }
  if ! _notify_send_telegram "$message"; then
    printf 'ERR\n'
    return 1
  fi
  log "alerte Telegram envoyée pour $(jq -r '.source' <<< "$event")" >&2
  printf 'OK\n'
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  nixlab_notify_main "$@"
fi
