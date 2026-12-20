# Journal d'événements NixLab et relais d'archivage.
#
# - dossier partagé /var/lib/nixlab-events (2775 root:nixlab-events) :
#   inbox/ (faits publiés, un fichier JSON immuable par fait), archive/
#   (faits traités, arborescence AAAA/MM, rétention nixlab.events.archiveDays),
#   dead-letter/ (événements invalides). Le dossier est monté en lecture seule
#   dans l'instance assistant-01 (assistant IA + notifications Telegram) ;
#   les faits et dossiers sont lisibles par le conteneur (0644/2775) ;
# - `nixlab-event` (scripts/event.sh) publie : `trap <unité>` pour OnFailure=
#   (état systemd + causes du journal) et `publish <kind> <source>` pour les
#   faits silencieux (health.ok, watchdog.ok, publications manuelles) ;
# - `nixlab-event-relay` (scripts/event-relay.sh) est un service longue durée
#   sans réseau ni secret : il archive les faits de inbox/ vers archive/ (ou
#   dead-letter/) et ne notifie plus : l'assistant lit l'archive et applique
#   la politique (avertissements/erreurs, cooldown par source+gravité, backoff) ;
# - `nixlab-event-trap@.service` est un oneshot sandboxé (DynamicUser, groupe
#   nixlab-events, lecture seule du journal) qui publie l'échec d'une unité.
{ config, lib, pkgs, ... }:

let
  cfg = config.nixlab;
  eventsDir = cfg.events.dir;
  eventsGroup = "nixlab-events";

  eventDeps = with pkgs; [
    bash
    coreutils
    gawk
    gnugrep
    jq
    systemd
    util-linux
  ];

  eventCli = pkgs.writeScriptBin "nixlab-event" ''
    #!${pkgs.bash}/bin/bash
    set -euo pipefail
    export PATH=${lib.makeBinPath eventDeps}:/run/current-system/sw/bin:$PATH
    export NIXLAB_EVENT_PACKAGED=1
    export NIXLAB_EVENTS_DIR=${lib.escapeShellArg eventsDir}
    LOG_PREFIX=event
    source ${../../scripts/lib.sh}
    source ${../../scripts/event.sh}
    nixlab_event_main "$@"
  '';

  relayDeps = with pkgs; [
    bash
    coreutils
    findutils
    gawk
    gnugrep
    jq
  ];

  relayCli = pkgs.writeScriptBin "nixlab-event-relay" ''
    #!${pkgs.bash}/bin/bash
    set -euo pipefail
    export PATH=${lib.makeBinPath relayDeps}:/run/current-system/sw/bin:$PATH
    export NIXLAB_EVENT_RELAY_PACKAGED=1
    export NIXLAB_EVENTS_DIR=${lib.escapeShellArg eventsDir}
    export EVENT_ARCHIVE_DAYS=${toString cfg.events.archiveDays}
    LOG_PREFIX=event-relay
    source ${../../scripts/lib.sh}
    source ${../../scripts/event-relay.sh}
    nixlab_event_relay_main "$@"
  '';
in
{
  users.groups.${eventsGroup} = { };

  environment.systemPackages = [
    eventCli
    relayCli
  ];

  # Dossier d'événements partagé : setgid pour que les fichiers publiés
  # restent archivable par le groupe nixlab-events ; monde rx + fichiers 0644
  # pour la lecture depuis le conteneur assistant (UID décalé, montage ro).
  systemd.tmpfiles.rules = [
    "d ${eventsDir} 2775 root ${eventsGroup} -"
    "d ${eventsDir}/inbox 2775 root ${eventsGroup} -"
    "d ${eventsDir}/archive 2775 root ${eventsGroup} -"
    "d ${eventsDir}/dead-letter 2775 root ${eventsGroup} -"
  ];

  # Publication d'un événement unit.failed (déclenchée par OnFailure= des
  # unités de santé, sauvegarde et surveillance ; hooks en fin de fichier).
  systemd.services."nixlab-event-trap@" = {
    description = "Publication d'un événement d'échec pour %i";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${eventCli}/bin/nixlab-event trap %i";
      TimeoutStartSec = "30s";
      Nice = 10;
      DynamicUser = true;
      SupplementaryGroups = [ eventsGroup "systemd-journal" ];
      UMask = "0007";
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      ProtectSystem = "strict";
      ProtectHome = "yes";
      ReadWritePaths = [ "${eventsDir}/inbox" ];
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
      # systemctl (D-Bus) et journalctl (sockets du journal) : Unix seulement.
      RestrictAddressFamilies = [ "AF_UNIX" "AF_NETLINK" ];
    };
  };

  # Archiveur : longue durée, sans réseau ni secret ; lit inbox/ et range
  # chaque fait dans archive/AAAA/MM/ (ou dead-letter/ si invalide).
  systemd.services.nixlab-event-relay = {
    description = "Archiveur des événements NixLab (inbox → archive)";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "simple";
      ExecStart = "${relayCli}/bin/nixlab-event-relay";
      Restart = "always";
      RestartSec = 5;
      TimeoutStopSec = "15s";
      Nice = 10;
      DynamicUser = true;
      SupplementaryGroups = [ eventsGroup ];
      ReadWritePaths = [ eventsDir ];
      # 0002 : les dossiers AAAA/MM créés par le relais naissent en 2775
      # (setgid hérité de archive/, groupe nixlab-events) et restent lisibles
      # par l'assistant monté en lecture seule sous un UID décalé.
      UMask = "0002";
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
    };
  };

  # Hooks d'échec : publient un fait unit.failed dans le journal
  # d'événements ; l'assistant lit l'archive et notifie selon sa politique
  # (avertissements/erreurs, cooldown par source+gravité, backoff).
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
