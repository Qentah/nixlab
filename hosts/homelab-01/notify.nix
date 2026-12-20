# Envoi Telegram des événements NixLab (hôte uniquement).
#
# - `nixlab-notify` est le service de sortie : il lit un événement JSON sur
#   stdin et l'envoie via l'API Bot Telegram officielle. Aucune politique,
#   aucun accès au journal ni à systemd ;
# - `nixlab-notify.socket` (socket UNIX /run/nixlab-notify.sock, groupe
#   nixlab-events) active `nixlab-notify@.service` à la demande ; le relais
#   `nixlab-event-relay` (events.nix) est le seul client et décide de ce qui
#   est notifié (cooldown persistant côté relais) ;
# - les `OnFailure=` des unités de santé, sauvegarde et surveillance pointent
#   vers `nixlab-event-trap@.service` (events.nix) : ils publient un fait dans
#   le journal d'événements, pas une notification ;
# - chaque instance tourne avec DynamicUser et un sandbox systemd strict
#   (système en lecture seule, aucun accès aux secrets de l'hôte, capacités
#   vidées) ; le jeton est fourni par LoadCredential depuis
#   /etc/nixlab/telegram.env (0600 root), installé par deploy.sh host ;
# - sans /etc/nixlab/telegram.env, ConditionFileNotEmpty saute le socket et
#   l'unité : aucune erreur et aucune notification. Les événements restent
#   dans inbox/ jusqu'à disponibilité du service.
{ config, lib, pkgs, ... }:

let
  cfg = config.nixlab;

  notifyDeps = with pkgs; [
    bash
    coreutils
    curl
    jq
  ];

  notifyCli = pkgs.writeScriptBin "nixlab-notify" ''
    #!${pkgs.bash}/bin/bash
    set -euo pipefail
    export PATH=${lib.makeBinPath notifyDeps}:/run/current-system/sw/bin:$PATH
    export NIXLAB_NOTIFY_PACKAGED=1
    export NIXLAB_TELEGRAM_ENV_FILE=/etc/nixlab/telegram.env
    LOG_PREFIX=notify
    source ${../../scripts/lib.sh}
    source ${../../scripts/notify.sh}
    nixlab_notify_main "$@"
  '';
in
{
  environment.systemPackages = [ notifyCli ];

  # Socket UNIX : le relais y dépose un événement, systemd instancie le
  # service de notification par connexion (Accept=yes).
  systemd.sockets.nixlab-notify = {
    description = "Socket du service de notification Telegram NixLab";
    wantedBy = [ "sockets.target" ];
    unitConfig.ConditionFileNotEmpty = "/etc/nixlab/telegram.env";
    socketConfig = {
      ListenStream = "/run/nixlab-notify.sock";
      Service = "nixlab-notify@.service";
      Accept = true;
      SocketMode = "0660";
      SocketUser = "root";
      SocketGroup = "nixlab-events";
      RemoveOnStop = true;
    };
  };

  systemd.services."nixlab-notify@" = {
    description = "Notification Telegram d'un événement NixLab (%i)";
    unitConfig.ConditionFileNotEmpty = "/etc/nixlab/telegram.env";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${notifyCli}/bin/nixlab-notify";
      StandardInput = "socket";
      StandardOutput = "socket";
      StandardError = "journal";
      TimeoutStartSec = "120s";
      Nice = 10;

      # Isolation légère du processus de notification : aucun secret de
      # l'hôte accessible, aucun privilège, réseau sortant seulement.
      DynamicUser = true;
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

  # Hooks d'échec : publient un fait unit.failed dans le journal
  # d'événements ; le relais décide ensuite de notifier ou non.
  systemd.services.nixlab-health.unitConfig.OnFailure = "nixlab-event-trap@%n.service";
  systemd.services.nixlab-health-deep.unitConfig.OnFailure = "nixlab-event-trap@%n.service";
  systemd.services.nixlab-vault-snapshot.unitConfig.OnFailure = "nixlab-event-trap@%n.service";
  systemd.services.nixlab-vault-export.unitConfig.OnFailure = "nixlab-event-trap@%n.service";
  systemd.services.nixlab-schedule-watchdog.unitConfig.OnFailure = "nixlab-event-trap@%n.service";

  # Les minuteries elles-mêmes peuvent échouer (déclenchement impossible) :
  # même mécanisme, avec un libellé « minuterie » dans le message.
  systemd.timers.nixlab-health.unitConfig.OnFailure = "nixlab-event-trap@%n.service";
  systemd.timers.nixlab-health-deep.unitConfig.OnFailure = "nixlab-event-trap@%n.service";
  systemd.timers.nixlab-vault-snapshot.unitConfig.OnFailure = "nixlab-event-trap@%n.service";
  systemd.timers.nixlab-vault-export.unitConfig.OnFailure = "nixlab-event-trap@%n.service";
  systemd.timers.nixlab-schedule-watchdog.unitConfig.OnFailure = "nixlab-event-trap@%n.service";
}
