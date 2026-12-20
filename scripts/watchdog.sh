#!/usr/bin/env bash
# Surveillance indépendante des tâches planifiées NixLab.
#
# Vérifie que les quatre minuteries systemd (santé légère, santé approfondie,
# snapshot local horaire, export hors site quotidien) sont actives et que leur
# dernière activité (déclenchement, ou activation à défaut) n'a pas dépassé
# son seuil. En cas d'anomalie, le service échoue après avoir journalisé des
# lignes `[watchdog] AVERTISSEMENT : …` ; `OnFailure=` (notify.nix) déclenche
# l'alerte Telegram, dont le détail reprend ces lignes. Le contrôle léger
# vérifie en retour la minuterie de surveillance (couverture mutuelle).
#
# Constantes injectées par le wrapper Nix (watchdog.nix) ou dérivées de
# lab.env en mode dépôt : MAX_LIGHT_AGE, MAX_DEEP_AGE, MAX_SNAPSHOT_AGE,
# MAX_ARCHIVE_AGE. Aucun secret lu, aucun état modifié.
set -euo pipefail

LOG_PREFIX="${LOG_PREFIX:-watchdog}"

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  _watchdog_scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # shellcheck source=/dev/null
  . "${_watchdog_scripts_dir}/lab.env"
  # shellcheck source=/dev/null
  . "${_SCRIPTS_DIR}/lib.sh"
  unset _watchdog_scripts_dir
fi

# Époque (secondes) de la dernière activité observable de la minuterie :
# dernier déclenchement s'il est plus récent que l'activation, sinon activation
# (une minuterie qui n'a encore jamais tiré — déploiement neuf, reboot avant
# le créneau — bénéficie ainsi d'une grâce naturelle sans fichier d'état).
_watchdog_timer_epoch() { # _watchdog_timer_epoch <minuterie.timer>
  local timer="$1" last active
  last="$(systemctl show "$timer" -p LastTriggerUSec --value --timestamp=unix 2>/dev/null || true)"
  active="$(systemctl show "$timer" -p ActiveEnterTimestamp --value --timestamp=unix 2>/dev/null || true)"
  last="${last#@}"
  active="${active#@}"
  case "$last" in ''|*[!0-9]*) last="" ;; esac
  case "$active" in ''|*[!0-9]*) active=0 ;; esac
  if [ -n "$last" ] && [ "$last" -ge "$active" ]; then
    printf '%s' "$last"
  else
    printf '%s' "$active"
  fi
}

nixlab_watchdog_main() {
  local -a timers=(
    nixlab-health.timer
    nixlab-health-deep.timer
    nixlab-vault-snapshot.timer
    nixlab-vault-export.timer
  )
  local -a labels=(
    "contrôle léger de santé"
    "contrôle approfondi de santé"
    "snapshot local"
    "export hors site"
  )
  local -a max_ages=(
    "${MAX_LIGHT_AGE:?MAX_LIGHT_AGE manquant}"
    "${MAX_DEEP_AGE:?MAX_DEEP_AGE manquant}"
    "${MAX_SNAPSHOT_AGE:?MAX_SNAPSHOT_AGE manquant}"
    "${MAX_ARCHIVE_AGE:?MAX_ARCHIVE_AGE manquant}"
  )
  local now age epoch state errors=0 i timer label max_age
  if [ "$#" -ne 0 ]; then
    die "aucun argument attendu"
  fi
  require_cmd systemctl
  require_cmd date
  now="$(date -u +%s)"

  for i in "${!timers[@]}"; do
    timer="${timers[$i]}"
    label="${labels[$i]}"
    max_age="${max_ages[$i]}"
    case "$max_age" in
      ''|*[!0-9]*) die "seuil invalide pour $timer : « ${max_age} »" ;;
    esac
    if ! systemctl is-active --quiet "$timer"; then
      state="$(systemctl is-active "$timer" 2>/dev/null || true)"
      log_warn "minuterie $timer non active (état : ${state:-inconnu}) : la tâche « $label » ne sera pas lancée — vérifier « systemctl status $timer »"
      errors=$((errors + 1))
      continue
    fi
    epoch="$(_watchdog_timer_epoch "$timer")"
    if [ -z "$epoch" ] || [ "$epoch" -eq 0 ]; then
      log_warn "minuterie $timer active mais aucune date de déclenchement/activation lisible : la tâche « $label » ne s'exécute pas comme prévu — vérifier « systemctl status $timer »"
      errors=$((errors + 1))
      continue
    fi
    age=$((now - epoch))
    [ "$age" -ge 0 ] || age=0
    if [ "$age" -gt "$max_age" ]; then
      log_warn "minuterie $timer sans dernière activité depuis ${age}s (seuil ${max_age}s) : la tâche « $label » ne s'exécute plus comme prévu — vérifier « systemctl status $timer » et « journalctl -u $timer »"
      errors=$((errors + 1))
    else
      log "OK : minuterie $timer active, dernière activité il y a ${age}s (seuil ${max_age}s)"
    fi
  done

  if [ "$errors" -gt 0 ]; then
    log_warn "surveillance des tâches planifiées : ${errors} anomalie(s) — voir ci-dessus"
    return 1
  fi
  # Fait silencieux (watchdog.ok) publié dans le journal d'événements ; les
  # anomalies passent par OnFailure= → nixlab-event-trap@.
  local cli="${NIXLAB_EVENT_CLI:-nixlab-event}" rc=0
  if command -v "$cli" >/dev/null 2>&1; then
    "$cli" publish "watchdog.ok" "nixlab-schedule-watchdog.service" >/dev/null 2>&1 || rc=$?
  elif [ -n "${REPO_DIR:-}" ] && [ -f "${REPO_DIR}/scripts/event.sh" ]; then
    bash "${REPO_DIR}/scripts/event.sh" publish "watchdog.ok" "nixlab-schedule-watchdog.service" >/dev/null 2>&1 || rc=$?
  else
    log_warn "publication de l'événement watchdog.ok impossible : nixlab-event introuvable"
  fi
  [ "$rc" -eq 0 ] || log_warn "publication de l'événement watchdog.ok échouée (code $rc)"
  log "OK : les 4 minuteries planifiées sont actives et récentes"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  nixlab_watchdog_main "$@"
fi
