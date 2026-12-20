#!/usr/bin/env bash
# Journal d'événements NixLab : publication de faits dans le dossier partagé.
#
# Un fait = un fichier JSON immuable dans <EVENTS_DIR>/inbox/, écrit
# atomiquement (fichier temporaire puis renommage). Les producteurs ne
# connaissent ni Telegram ni le relais : systemd (OnFailure=), la santé et le
# watchdog publient ici ; un futur conteneur d'analyse lira le même dossier
# (archive/ + inbox/).
#
# Usage :
#   nixlab-event trap <unité>                 fait « unit.failed » d'une unité
#   nixlab-event publish <kind> <source> [cause...]
#   nixlab-event --help
#
# Deux modes d'exécution :
#   - dépôt : `bash scripts/event.sh …` (source lab.env + lib.sh) ;
#   - paquet Nix `nixlab-event` (hosts/homelab-01/events.nix) : constantes
#     injectées par le wrapper, lib.sh sourcé avant ce fichier.
set -euo pipefail

LOG_PREFIX="${LOG_PREFIX:-event}"

if [ "${NIXLAB_EVENT_PACKAGED:-0}" != "1" ]; then
  _event_scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # shellcheck source=/dev/null
  . "${_event_scripts_dir}/lab.env"
  # shellcheck source=/dev/null
  . "${_SCRIPTS_DIR}/lib.sh"
  unset _event_scripts_dir
fi

_NIXLAB_EVENTS_DIR="${NIXLAB_EVENTS_DIR:-${EVENTS_DIR:-}}"
[ -n "$_NIXLAB_EVENTS_DIR" ] || die "répertoire d'événements non défini (EVENTS_DIR / NIXLAB_EVENTS_DIR)"

usage() {
  cat <<'USAGE'
Usage : nixlab-event trap <unité> | publish <kind> <source> [cause...] | --help

  trap <unité>    publie un événement unit.failed (état systemd, code, causes
                  extraites du journal de l'invocation en échec)
  publish <kind> <source> [cause...]
                  publie un fait explicite (ex. health.ok, watchdog.ok)
  --help, -h      affiche cette aide
USAGE
}

_event_require_tools() {
  local tool
  for tool in cat chmod cut date jq mkdir mktemp mv od tr; do
    require_cmd "$tool"
  done
}

_event_slug() {
  printf '%s' "$1" | tr -c 'A-Za-z0-9_.-' '_' | cut -c1-60
}

_event_systemd_field() { # <unité> <propriété>
  local value
  value="$(systemctl show -p "$2" --value "$1" 2>/dev/null | head -n 1 | tr -cd 'A-Za-z0-9_.@:-' || true)"
  printf '%s' "$value"
}

_event_trigger_unit() { # <unité> → minuterie déclencheuse (premier jeton valide)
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

# Extrait au plus deux lignes utiles ([health]/[backup]/[watchdog]) du journal
# de l'invocation en échec. Aucun journal brut n'est publié ; l'absence
# d'accès au journal est silencieuse.
_event_journal_causes() { # <unité>
  local unit="$1" inv journal
  command -v journalctl >/dev/null 2>&1 || return 0
  inv="$(_event_systemd_field "$unit" InvocationID)"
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

# Écrit un événement JSON immuable dans inbox/ (atomique).
_event_write() { # <kind> <source> <result> <exec_status> <unit_state> <unit_file_state> <triggered_by> <cause...>
  local kind="$1" source="$2" result="$3" status="$4" state="$5" file_state="$6" trigger="$7"
  shift 7
  local inbox host now stamp id rand source_slug tmp causes_json json
  inbox="${_NIXLAB_EVENTS_DIR}/inbox"
  mkdir -p -- "$inbox" || die "impossible de créer le dossier d'événements $inbox"
  [ -w "$inbox" ] || die "dossier d'événements non inscriptible : $inbox"
  host="$(cat /proc/sys/kernel/hostname 2>/dev/null | head -n 1 | tr -cd 'A-Za-z0-9_.-' || true)"
  : "${host:=hote}"
  now="$(date -u +%s)"
  stamp="$(date -u -d "@$now" +%Y%m%dT%H%M%SZ)"
  rand="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
  source_slug="$(_event_slug "$source")"
  id="${stamp}-${source_slug}-${rand}"

  if [ "$#" -gt 0 ]; then
    causes_json="$(printf '%s\n' "$@" | jq -R . | jq -s .)"
  else
    causes_json='[]'
  fi
  json="$(jq -n -c \
    --argjson schema 1 \
    --arg id "$id" \
    --argjson ts "$now" \
    --arg host "$host" \
    --arg kind "$kind" \
    --arg source "$source" \
    --arg result "$result" \
    --arg exec_status "$status" \
    --arg unit_state "$state" \
    --arg unit_file_state "$file_state" \
    --arg triggered_by "$trigger" \
    --argjson causes "$causes_json" \
    '{schema:$schema, id:$id, ts:$ts, host:$host, kind:$kind, source:$source,
      result:$result, exec_status:$exec_status, unit_state:$unit_state,
      unit_file_state:$unit_file_state, triggered_by:$triggered_by,
      causes:$causes}')" \
    || die "impossible de sérialiser l'événement $kind/$source"
  tmp="$(mktemp "$inbox/.tmp.XXXXXX")" || die "impossible de créer le fichier temporaire d'événement"
  printf '%s\n' "$json" > "$tmp" || { rm -f "$tmp"; die "impossible d'écrire l'événement $kind/$source"; }
  # Fait non secret : lisible par le conteneur assistant (montage lecture seule,
  # UID décalé) et par les archives ; le dossier reste non inscriptible pour lui.
  chmod 0644 -- "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$inbox/${id}.json" || { rm -f "$tmp"; die "impossible de publier l'événement $kind/$source"; }
  log "événement publié : $kind ($source) → inbox/${id}.json"
}

nixlab_event_main() {
  local mode="${1:-}"
  case "$mode" in
    -h|--help|help)
      usage
      return 0
      ;;
    trap)
      [ "$#" -eq 2 ] || { usage >&2; die "trap attend exactement une unité systemd"; }
      local unit="$2" result status state file_state trigger
      local -a causes=()
      [[ "$unit" =~ ^[A-Za-z0-9][A-Za-z0-9_.@:-]*$ ]] || die "unité invalide (nom d'unité systemd attendu)"
      [ "${#unit}" -le 200 ] || die "unité invalide (nom trop long)"
      _event_require_tools
      require_cmd systemctl
      result="$(_event_systemd_field "$unit" Result)"
      status="$(_event_systemd_field "$unit" ExecMainStatus)"
      state="$(_event_systemd_field "$unit" ActiveState)"
      file_state="$(_event_systemd_field "$unit" UnitFileState)"
      trigger="$(_event_trigger_unit "$unit")"
      while IFS= read -r line; do
        [ -n "$line" ] && causes+=("$line")
      done < <(_event_journal_causes "$unit")
      _event_write "unit.failed" "$unit" "${result:-inconnu}" "${status:-}" "${state:-}" "${file_state:-}" "$trigger" "${causes[@]}"
      ;;
    publish)
      [ "$#" -ge 3 ] || { usage >&2; die "publish attend <kind> <source> [cause...]"; }
      local kind="$2" source="$3"
      shift 3
      [[ "$kind" =~ ^[a-z][a-z0-9_.-]{1,60}$ ]] || die "kind invalide : « $kind » (minuscules, chiffres, _ . -)"
      [[ "$source" =~ ^[A-Za-z0-9][A-Za-z0-9_.@:-]*$ ]] || die "source invalide : « $source »"
      [ "${#source}" -le 200 ] || die "source invalide (nom trop long)"
      _event_require_tools
      _event_write "$kind" "$source" "" "" "" "" "" "$@"
      ;;
    *)
      usage >&2
      die "argument inconnu ou manquant : « ${mode:-} »"
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  nixlab_event_main "$@"
fi
