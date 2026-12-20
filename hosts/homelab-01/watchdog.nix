# Surveillance indépendante des tâches planifiées NixLab :
#   - `nixlab-schedule-watchdog.service` + `.timer` (toutes les 5 min, décalé
#     du contrôle de santé) vérifient que les quatre minuteries planifiées
#     (santé légère, santé approfondie, snapshot local, export hors site) sont
#     actives et que leur dernier déclenchement/activation n'est pas trop
#     ancien selon les seuils nixlab.health.* / nixlab.backup.* ;
#   - en cas de manquement, le service échoue après avoir écrit des lignes
#     `[watchdog] AVERTISSEMENT : …` dans son journal ; `OnFailure=` (déclaré
#     dans notify.nix) déclenche `nixlab-event-trap@.service`, qui publie un
#     fait `unit.failed` (causes extraites du journal) dans le journal
#     d'événements ; le relais décide ensuite de la notification Telegram ;
#   - en cas de succès, un fait silencieux `watchdog.ok` est publié ;
#   - le contrôle léger `nixlab-health` vérifie en retour que la minuterie de
#     surveillance est active et récente : les deux se couvrent mutuellement.
# Les constantes viennent de nixlab.* (modules/common.nix) ; le wrapper les
# injecte en variables d'environnement puis source lib.sh et watchdog.sh.
{ config, lib, pkgs, ... }:

let
  cfg = config.nixlab;

  watchdogDeps = with pkgs; [
    bash
    coreutils
    systemd
  ];

  watchdogCli = pkgs.writeScriptBin "nixlab-schedule-watchdog" ''
    #!${pkgs.bash}/bin/bash
    set -euo pipefail
    export PATH=${lib.makeBinPath watchdogDeps}:/run/current-system/sw/bin:$PATH
    export MAX_LIGHT_AGE=${toString cfg.health.lightMaxAgeSeconds}
    export MAX_DEEP_AGE=${toString cfg.health.deepMaxAgeSeconds}
    export MAX_SNAPSHOT_AGE=${toString cfg.backup.maxSnapshotAgeSeconds}
    export MAX_ARCHIVE_AGE=${toString cfg.backup.maxArchiveAgeSeconds}
    LOG_PREFIX=watchdog
    source ${../../scripts/lib.sh}
    source ${../../scripts/watchdog.sh}
    nixlab_watchdog_main "$@"
  '';
in
{
  environment.systemPackages = [ watchdogCli ];

  systemd.services.nixlab-schedule-watchdog = {
    description = "Surveillance des tâches planifiées NixLab (minuteries et déclenchements)";
    serviceConfig = {
      Type = "oneshot";
      Nice = 10;
      TimeoutStartSec = "1min";
    };
    script = "exec ${watchdogCli}/bin/nixlab-schedule-watchdog";
  };

  # Décalé des ticks de santé (:00/:15/:30/:45) pour observer un déclenchement
  # déjà enregistré. Persistent=false : au boot, le contrôle léger tolère
  # l'absence de premier déclenchement via l'activation de la minuterie.
  systemd.timers.nixlab-schedule-watchdog = {
    description = "Minuterie de surveillance des tâches planifiées NixLab";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:2/5";
      Persistent = false;
      AccuracySec = "30s";
    };
  };
}
