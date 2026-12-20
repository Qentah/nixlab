#!/usr/bin/env bash
# Notifications Telegram des échecs d'unités systemd NixLab.
#
# Usage :
#   nixlab-notify <unité-en-échec>   alerte d'échec (appelée par OnFailure=)
#   nixlab-notify --test             envoie un message de test, sans état
#   nixlab-notify --help             aide
#
# Le jeton et le chat_id sont lus dans /etc/nixlab/telegram.env (0600 root) ou,
# sous systemd, dans le fichier fourni par LoadCredential. Le jeton n'apparaît
# jamais dans les arguments de curl (URL transmise par --config sur stdin), ni
# dans les journaux. Les alertes sont limitées par unité avec un cooldown
# persistant ; un échec d'envoi n'enregistre pas l'alerte comme envoyée.
#
# Deux modes d'exécution :
#   - dépôt : `bash scripts/notify.sh ...` (source lab.env + lib.sh) ;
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
_NIXLAB_NOTIFY_STATE_FILE="${NIXLAB_NOTIFY_STATE_FILE:-/var/lib/nixlab-notify/notify-state.env}"
_NIXLAB_NOTIFY_LOCK_FILE="${NIXLAB_NOTIFY_LOCK_FILE:-/var/lib/nixlab-notify/notify.lock}"
_NIXLAB_NOTIFY_LOCK_WAIT="${NIXLAB_NOTIFY_LOCK_WAIT:-60}"
_NOTIFY_LOCK_FD=""
_NOTIFY_LOCK_HELD=0

usage() {
  cat <<'USAGE'
Usage : nixlab-notify <unité-en-échec> | --test | --help

  <unité-en-échec>   envoie l'alerte Telegram d'échec de l'unité systemd
                     (anti-spam par cooldown persistant)
  --test             envoie un message de test sans lire ni modifier l'état
  --help, -h         affiche cette aide
USAGE
}

_notify_require_tools() {
  local tool
  for tool in awk chmod curl cut date dirname jq mkdir mktemp mv stat tr; do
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

_notify_lock_acquire() {
  local file="$_NIXLAB_NOTIFY_LOCK_FILE" dir rc=0
  case "$_NIXLAB_NOTIFY_LOCK_WAIT" in
    ''|*[!0-9]*) die "durée d'attente du verrou de notification invalide : « $_NIXLAB_NOTIFY_LOCK_WAIT »" ;;
  esac
  require_cmd flock
  dir="$(dirname "$file")"
  mkdir -p -- "$dir" || die "impossible de créer le dossier du verrou de notification : $dir"
  if [ ! -e "$file" ]; then
    (umask 022; : > "$file") || die "impossible de créer le verrou de notification : $file"
    chmod 0644 "$file" || die "impossible de régler les permissions du verrou de notification : $file"
  fi
  [ -r "$file" ] || die "verrou de notification illisible : $file"
  exec {_NOTIFY_LOCK_FD}<"$file" || die "impossible d'ouvrir le verrou de notification : $file"
  flock -w "$_NIXLAB_NOTIFY_LOCK_WAIT" -E 75 "$_NOTIFY_LOCK_FD" || rc=$?
  if [ "$rc" -ne 0 ]; then
    exec {_NOTIFY_LOCK_FD}<&-
    _NOTIFY_LOCK_FD=""
    _NOTIFY_LOCK_HELD=0
    if [ "$rc" -eq 75 ]; then
      return 1
    fi
    die "échec du verrouillage de notification $file (flock code $rc)"
  fi
  _NOTIFY_LOCK_HELD=1
  return 0
}

_notify_lock_release() {
  if [ "${_NOTIFY_LOCK_HELD:-0}" -eq 1 ]; then
    exec {_NOTIFY_LOCK_FD}<&-
    _NOTIFY_LOCK_FD=""
    _NOTIFY_LOCK_HELD=0
  fi
}

_notify_hostname() {
  local host
  host="$(hostname 2>/dev/null | head -n 1 | tr -cd 'A-Za-z0-9_.-' || true)"
  printf '%s' "${host:-hote}"
}

_notify_systemd_field() { # _notify_systemd_field <unité> <propriété>
  local value
  value="$(systemctl show -p "$2" --value "$1" 2>/dev/null | head -n 1 | tr -cd 'A-Za-z0-9_.-' || true)"
  printf '%s' "$value"
}

_notify_state_key() { # _notify_state_key <unité>
  printf 'LAST_SENT_%s' "$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '_' | tr '[:lower:]' '[:upper:]')"
}

_notify_last_sent() { # _notify_last_sent <clé>
  local key="$1" value="0"
  if [ -r "$_NIXLAB_NOTIFY_STATE_FILE" ]; then
    value="$(awk -F= -v k="$key" '$1 == k { print $2; exit }' "$_NIXLAB_NOTIFY_STATE_FILE" || true)"
  fi
  case "$value" in
    ''|*[!0-9]*) value=0 ;;
  esac
  printf '%s' "$value"
}

_notify_record_sent() { # _notify_record_sent <clé> <epoch>
  local key="$1" now="$2" file="$_NIXLAB_NOTIFY_STATE_FILE" tmp
  mkdir -p -- "$(dirname "$file")" || die "impossible de créer le dossier d'état de notification : $(dirname "$file")"
  tmp="$(mktemp "${file}.tmp.XXXXXX")" || die "impossible de créer le fichier temporaire d'état de notification"
  chmod 0600 "$tmp" || { rm -f "$tmp"; die "impossible de régler les permissions de l'état de notification"; }
  {
    if [ -f "$file" ]; then
      awk -F= -v k="$key" '$1 != k' "$file" || { rm -f "$tmp"; die "impossible de lire le fichier d'état de notification : $file"; }
    fi
    printf '%s=%s\n' "$key" "$now"
  } > "$tmp" || { rm -f "$tmp"; die "impossible d'écrire l'état de notification"; }
  mv -f -- "$tmp" "$file" || { rm -f "$tmp"; die "impossible d'actualiser l'état de notification"; }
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

# Unité déclencheuse (minuterie) d'un service en échec, si elle est connue.
_notify_trigger_unit() { # _notify_trigger_unit <unité>
  local raw token
  raw="$(systemctl show -p TriggeredBy --value "$1" 2>/dev/null || true)"
  for token in $raw; do
    if [[ "$token" =~ ^[A-Za-z0-9][A-Za-z0-9_.@:-]*$ ]] && [ "${#token}" -le 200 ]; then
      printf '%s' "$token"
      return 0
    fi
  done
  return 0
}

# Extrait au plus deux lignes d'erreur/avertissement émises par nos propres
# scripts ([health]/[backup]/[watchdog]) pour l'invocation en échec. Aucun
# journal brut n'est envoyé, et l'absence d'accès au journal est silencieuse.
_notify_journal_detail() { # _notify_journal_detail <unité>
  local unit="$1" inv journal
  command -v journalctl >/dev/null 2>&1 || return 0
  inv="$(_notify_systemd_field "$unit" InvocationID)"
  if [ -n "$inv" ]; then
    journal="$(journalctl -u "$unit" "_SYSTEMD_INVOCATION_ID=$inv" -n 80 --no-pager -o cat 2>/dev/null || true)"
  else
    journal="$(journalctl -u "$unit" -n 80 --no-pager -o cat 2>/dev/null || true)"
  fi
  [ -n "$journal" ] || return 0
  printf '%s\n' "$journal" | awk '
    /ERREUR : |AVERTISSEMENT : / {
      line=$0
      sub(/^\[[a-z]+\] /, "", line)
      sub(/^(ERREUR|AVERTISSEMENT) : /, "", line)
      # Lignes recapitulatives : ne garder que les causes.
      if (line ~ /^surveillance des tâches planifiées : [0-9]+ anomalie/ || line ~ /^santé dégradée : [0-9]+ avertissement/) next
      if (line == "" || line in seen) next
      seen[line]=1
      lines[++n]=line
    }
    END { start=(n>2?n-1:1); for(i=start;i<=n;i++) print lines[i] }
  ' | while IFS= read -r line; do
    [ -n "$line" ] || continue
    [ "${#line}" -le 220 ] || line="${line:0:219}…"
    printf '%s\n' "$line"
  done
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

nixlab_notify_main() {
  local mode="${1:-}" unit="" host message state_key now_epoch last elapsed result status
  local host_html unit_html unit_label result_label detail detail_line icon title trigger trigger_html

  if [ "$#" -eq 0 ]; then
    usage >&2
    return 2
  fi
  case "$mode" in
    -h|--help|help)
      usage
      return 0
      ;;
  esac
  if [ "$#" -ne 1 ]; then
    usage >&2
    return 2
  fi
  case "${NOTIFY_COOLDOWN_SECONDS:-}" in
    ''|*[!0-9]*) die "NOTIFY_COOLDOWN_SECONDS invalide : « ${NOTIFY_COOLDOWN_SECONDS:-} »" ;;
  esac

  _notify_require_tools
  _notify_load_config
  host="$(_notify_hostname)"
  host_html="$(_notify_html_escape "$host")"

  if [ "$mode" = "--test" ]; then
    message="$(printf '✅ <b>NixLab · test Telegram</b>\n\n👋 Les notifications d’alerte de <b>%s</b> sont opérationnelles.\n\n🕒 %s' \
      "$host_html" "$(date '+%d/%m/%Y à %H:%M:%S %Z')")"
    if ! _notify_send_telegram "$message"; then
      return 1
    fi
    log "message de test Telegram envoyé ($host)"
    return 0
  fi

  unit="$mode"
  [[ "$unit" =~ ^[A-Za-z0-9][A-Za-z0-9_.@:-]*$ ]] \
    || die "unité invalide (nom d'unité systemd attendu)"
  [ "${#unit}" -le 200 ] || die "unité invalide (nom trop long)"
  require_cmd systemctl

  _notify_lock_acquire || die "verrou de notification occupé après ${_NIXLAB_NOTIFY_LOCK_WAIT}s (une autre alerte est en cours)"
  trap _notify_lock_release EXIT

  state_key="$(_notify_state_key "$unit")"
  now_epoch="$(date +%s)"
  case "$now_epoch" in
    ''|*[!0-9]*) _notify_lock_release; die "horodatage epoch invalide" ;;
  esac
  last="$(_notify_last_sent "$state_key")"
  if [ "$last" -gt 0 ]; then
    elapsed=$((now_epoch - last))
    if [ "$elapsed" -ge 0 ] && [ "$elapsed" -lt "$NOTIFY_COOLDOWN_SECONDS" ]; then
      log "alerte $unit déjà envoyée il y a ${elapsed}s (cooldown ${NOTIFY_COOLDOWN_SECONDS}s) : ignorée"
      _notify_lock_release
      return 0
    fi
  fi

  result="$(_notify_systemd_field "$unit" Result)"
  status="$(_notify_systemd_field "$unit" ExecMainStatus)"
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
  message+=$'\n'
  trigger="$(_notify_trigger_unit "$unit")"
  if [ -n "$trigger" ]; then
    trigger_html="$(_notify_html_escape "$trigger")"
    message+="$(printf '⏰ Planification : <code>%s</code>' "$trigger_html")"$'\n'
  fi
  if [[ "$unit" == *.timer ]]; then
    message+=$'\n💡 <b>Minuterie en échec : les exécutions planifiées peuvent ne plus être déclenchées.</b>\n'
  fi
  detail="$(_notify_journal_detail "$unit")"
  if [ -n "$detail" ]; then
    message+=$'\n📝 <b>Détail</b>\n'
    while IFS= read -r detail_line; do
      [ -n "$detail_line" ] || continue
      message+="• $(_notify_html_escape "$detail_line")"$'\n'
    done <<< "$detail"
  fi
  message+="$(printf '\n🕒 %s\n🔎 <code>journalctl -u %s -n 30</code>' \
    "$(date '+%d/%m/%Y à %H:%M:%S %Z')" "$unit_html")"

  if ! _notify_send_telegram "$message"; then
    _notify_lock_release
    return 1
  fi
  _notify_record_sent "$state_key" "$now_epoch"
  log "alerte Telegram envoyée pour $unit (cooldown ${NOTIFY_COOLDOWN_SECONDS}s)"
  _notify_lock_release
  return 0
}
