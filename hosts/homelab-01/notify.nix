# Notifications Telegram des échecs d'unités systemd NixLab (hôte uniquement).
#
# - `nixlab-notify` envoie une alerte via l'API Bot Telegram officielle ;
# - l'unité template `nixlab-notify@.service` est déclenchée par `OnFailure=`
#   des contrôles de santé (léger et approfondi) et des sauvegardes (snapshot
#   et export quotidien), sans jamais se rappeler elle-même ;
# - chaque instance tourne avec DynamicUser et un sandbox systemd strict
#   (système en lecture seule, aucun accès aux secrets de l'hôte, capacités
#   vidées) ; le jeton est fourni par LoadCredential depuis
#   /etc/nixlab/telegram.env (0600 root), installé par deploy.sh host ;
# - l'état anti-spam persiste dans StateDirectory=/var/lib/nixlab-notify
#   (0700, propriétaire dynamique géré par systemd) ;
# - sans /etc/nixlab/telegram.env, ConditionFileNotEmpty saute proprement
#   l'unité : aucune erreur et aucune notification.
{ config, lib, pkgs, ... }:

let
  cfg = config.nixlab;

  notifyDeps = with pkgs; [
    bash
    coreutils
    curl
    gawk
    jq
    systemd
    util-linux
  ];

  notifyCli = pkgs.writeScriptBin "nixlab-notify" ''
    #!${pkgs.bash}/bin/bash
    set -euo pipefail
    export PATH=${lib.makeBinPath notifyDeps}:/run/current-system/sw/bin:$PATH
    export NIXLAB_NOTIFY_PACKAGED=1
    export NOTIFY_COOLDOWN_SECONDS=${toString cfg.notify.cooldownSeconds}
    export NIXLAB_TELEGRAM_ENV_FILE=/etc/nixlab/telegram.env
    export NIXLAB_NOTIFY_STATE_FILE=/var/lib/nixlab-notify/notify-state.env
    export NIXLAB_NOTIFY_LOCK_FILE=/var/lib/nixlab-notify/notify.lock
    export NIXLAB_NOTIFY_LOCK_WAIT=60
    LOG_PREFIX=notify
    source ${../../scripts/lib.sh}
    source ${../../scripts/notify.sh}
    nixlab_notify_main "$@"
  '';
in
{
  environment.systemPackages = [ notifyCli ];

  systemd.services."nixlab-notify@" = {
    description = "Notification Telegram d'échec de %i";
    unitConfig.ConditionFileNotEmpty = "/etc/nixlab/telegram.env";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${notifyCli}/bin/nixlab-notify %i";
      TimeoutStartSec = "120s";
      Nice = 10;

      # Isolation légère du processus de notification : aucun secret de
      # l'hôte accessible, aucun privilège, réseau sortant seulement. Le
      # groupe systemd-journal permet uniquement de lire les lignes
      # d'erreur du journal pour l'unité en échec (détail du message) ;
      # le script n'en extrait que les lignes [health]/[backup] ERREUR ou
      # AVERTISSEMENT, jamais le journal brut.
      DynamicUser = true;
      SupplementaryGroups = [ "systemd-journal" ];
      StateDirectory = "nixlab-notify";
      StateDirectoryMode = "0700";
      LoadCredential = "telegram.env:/etc/nixlab/telegram.env";
      UMask = "0077";
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      ProtectSystem = "strict";
      ProtectHome = "yes";
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" ];
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
    };
  };

  # Hooks d'échec : le service de notification n'a volontairement pas de
  # OnFailure= (pas de boucle récursive si Telegram est indisponible).
  systemd.services.nixlab-health.unitConfig.OnFailure = "nixlab-notify@%n.service";
  systemd.services.nixlab-health-deep.unitConfig.OnFailure = "nixlab-notify@%n.service";
  systemd.services.nixlab-vault-snapshot.unitConfig.OnFailure = "nixlab-notify@%n.service";
  systemd.services.nixlab-vault-export.unitConfig.OnFailure = "nixlab-notify@%n.service";
  systemd.services.nixlab-schedule-watchdog.unitConfig.OnFailure = "nixlab-notify@%n.service";

  # Les minuteries elles-mêmes peuvent échouer (déclenchement impossible) :
  # même mécanisme, avec un libellé « minuterie » dans le message.
  systemd.timers.nixlab-health.unitConfig.OnFailure = "nixlab-notify@%n.service";
  systemd.timers.nixlab-health-deep.unitConfig.OnFailure = "nixlab-notify@%n.service";
  systemd.timers.nixlab-vault-snapshot.unitConfig.OnFailure = "nixlab-notify@%n.service";
  systemd.timers.nixlab-vault-export.unitConfig.OnFailure = "nixlab-notify@%n.service";
  systemd.timers.nixlab-schedule-watchdog.unitConfig.OnFailure = "nixlab-notify@%n.service";
}
