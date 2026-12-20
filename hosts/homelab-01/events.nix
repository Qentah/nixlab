# Journal d'événements NixLab et relais vers le service de notification.
#
# - dossier partagé /var/lib/nixlab-events (2770 root:nixlab-events) :
#   inbox/ (faits publiés, un fichier JSON immuable par fait), archive/
#   (faits traités, arborescence AAAA/MM, rétention nixlab.events.archiveDays),
#   dead-letter/ (événements invalides). Le dossier est prévu pour être monté
#   plus tard, en lecture seule, dans un conteneur d'analyse ;
# - `nixlab-event` (scripts/event.sh) publie : `trap <unité>` pour OnFailure=
#   (état systemd + causes du journal) et `publish <kind> <source>` pour les
#   faits silencieux (health.ok, watchdog.ok, publications manuelles) ;
# - `nixlab-event-relay` (scripts/event-relay.sh) est un service longue durée
#   sans réseau ni secret : il détecte les fichiers de inbox/, applique la
#   politique et le cooldown, puis sollicite `nixlab-notify` par le socket
#   UNIX /run/nixlab-notify.sock (déclaré dans notify.nix) ;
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
    gnused
    jq
    socat
    util-linux
  ];

  relayCli = pkgs.writeScriptBin "nixlab-event-relay" ''
    #!${pkgs.bash}/bin/bash
    set -euo pipefail
    export PATH=${lib.makeBinPath relayDeps}:/run/current-system/sw/bin:$PATH
    export NIXLAB_EVENT_RELAY_PACKAGED=1
    export NIXLAB_EVENTS_DIR=${lib.escapeShellArg eventsDir}
    export EVENT_ARCHIVE_DAYS=${toString cfg.events.archiveDays}
    export NOTIFY_COOLDOWN_SECONDS=${toString cfg.notify.cooldownSeconds}
    export NIXLAB_NOTIFY_SOCKET=/run/nixlab-notify.sock
    export NIXLAB_EVENT_RELAY_STATE_FILE=/var/lib/nixlab-event-relay/relay-state.env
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
  # restent lisibles/archivables par le groupe nixlab-events.
  systemd.tmpfiles.rules = [
    "d ${eventsDir} 2770 root ${eventsGroup} -"
    "d ${eventsDir}/inbox 2770 root ${eventsGroup} -"
    "d ${eventsDir}/archive 2770 root ${eventsGroup} -"
    "d ${eventsDir}/dead-letter 2770 root ${eventsGroup} -"
  ];

  # Publication d'un événement unit.failed (déclenchée par OnFailure= des
  # unités de santé, sauvegarde et surveillance ; voir notify.nix).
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

  # Détecteur/relais : longue durée, sans réseau ni secret ; lit inbox/,
  # archive, et passe les alertes à nixlab-notify via son socket UNIX.
  systemd.services.nixlab-event-relay = {
    description = "Relais des événements NixLab vers Telegram (inbox → notification)";
    wantedBy = [ "multi-user.target" ];
    after = [ "nixlab-notify.socket" ];
    wants = [ "nixlab-notify.socket" ];
    serviceConfig = {
      Type = "simple";
      ExecStart = "${relayCli}/bin/nixlab-event-relay";
      Restart = "always";
      RestartSec = 5;
      TimeoutStopSec = "15s";
      Nice = 10;
      DynamicUser = true;
      SupplementaryGroups = [ eventsGroup ];
      StateDirectory = "nixlab-event-relay";
      StateDirectoryMode = "0700";
      ReadWritePaths = [ eventsDir ];
      UMask = "0007";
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
      RestrictAddressFamilies = [ "AF_UNIX" ];
    };
  };
}
