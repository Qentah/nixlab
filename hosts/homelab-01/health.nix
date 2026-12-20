# Contrôle de santé NixLab en fonctionnement normal :
#   - `nixlab-health` (paquet CLI + commande système) : sondes légères
#     partagées avec `deploy.sh verify` (scripts/health.sh), planifiées toutes
#     les 15 minutes par nixlab-health.timer ;
#   - `nixlab-health --deep` : contrôle léger + drill d'intégrité SQLite du
#     dernier snapshot + présence de la dernière archive distante et de sa
#     somme SHA-256 sur chaque cible déclarée, planifié chaque semaine par
#     nixlab-health-deep.timer.
#   - sérialisation : un verrou flock exclusif sur /var/lib/nixlab/health.lock
#     est partagé par le contrôle léger, l'approfondi, les invocations manuelles
#     et `deploy.sh verify` ; une invocation périodique qui trouve le verrou
#     occupé est ignorée sans échec, verify attend le verrou (30 s max).
#
# Les constantes viennent de nixlab.* (modules/common.nix) ; le wrapper les
# injecte en variables d'environnement comme backup.nix, puis source lib.sh et
# health.sh. Les seuils et planifications sont cfg.health.* (surchargeables).
# Aucun secret n'est lu par les sondes légères ; le contrôle approfondi appelle
# `nixlab-vault-backup` (qui lit /etc/nixlab/backup.conf avec ses droits root)
# sans afficher d'identifiants.
{ config, lib, pkgs, ... }:

let
  cfg = config.nixlab;

  # Dépendances du wrapper nixlab-health (placées dans son PATH).
  healthDeps = with pkgs; [
    bash
    coreutils
    curl
    gawk
    gnugrep
    incus
    iproute2
    jq
    openssl
    tailscale
    util-linux
  ];

  healthCli = pkgs.writeScriptBin "nixlab-health" ''
    #!${pkgs.bash}/bin/bash
    set -euo pipefail
    # /run/current-system/sw/bin contient notamment nixlab-vault-backup
    # (installé par backup.nix dans environment.systemPackages), utilisé par
    # le mode --deep ; les outils de sonde propres au wrapper restent en tête.
    export PATH=${lib.makeBinPath healthDeps}:/run/current-system/sw/bin:$PATH
    export GATEWAY=${lib.escapeShellArg cfg.network.gateway}
    export HOST_LAN_IP=${lib.escapeShellArg cfg.network.hostLanIp}
    export POOL=${lib.escapeShellArg cfg.image.pool}
    export VAULT_INSTANCE=${lib.escapeShellArg cfg.instances.vault}
    export ASSISTANT_INSTANCE=${lib.escapeShellArg cfg.instances.assistant}
    export VAULT_IP=${lib.escapeShellArg cfg.network.vaultIp}
    export VAULTWARDEN_PORT=${toString cfg.vaultwardenPort}
    export INCUS_UI_PORT=${toString cfg.incusUiPort}
    export VAULT_PUBLIC_URL=${lib.escapeShellArg "https://vault.${cfg.baseDomain}:${toString cfg.vaultPublicPort}"}
    export INCUS_PUBLIC_URL=${lib.escapeShellArg "https://incus.${cfg.baseDomain}:${toString cfg.incusPublicPort}"}
    export MAX_SNAPSHOT_AGE=${toString cfg.backup.maxSnapshotAgeSeconds}
    export MAX_ARCHIVE_AGE=${toString cfg.backup.maxArchiveAgeSeconds}
    export MAX_LIGHT_AGE=${toString cfg.health.lightMaxAgeSeconds}
    export MAX_DEEP_AGE=${toString cfg.health.deepMaxAgeSeconds}
    export MAX_WATCHDOG_AGE=${toString cfg.health.watchdogMaxAgeSeconds}
    export DISK_WARN_PERCENT=${toString cfg.health.diskWarnPercent}
    export DISK_CRITICAL_PERCENT=${toString cfg.health.diskCriticalPercent}
    export TLS_WARN_DAYS=${toString cfg.health.tlsWarnDays}
    export NIXLAB_HEALTH_STATE_FILE=/var/lib/nixlab/health-state.env
    export NIXLAB_BACKUP_STATE_FILE=/var/lib/nixlab/backup-state.env
    export NIXLAB_BACKUP_CONF_FILE=/etc/nixlab/backup.conf
    export NIXLAB_TAILSCALE_AUTHKEY_FILE=/etc/nixlab/tailscale.authkey
    LOG_PREFIX=health
    source ${../../scripts/lib.sh}
    source ${../../scripts/health.sh}
    nixlab_health_main "$@"
  '';
in
{
  environment.systemPackages = [
    healthCli
    # Outils nécessaires aussi à `deploy.sh verify` exécuté depuis le clone
    # (hors wrapper) : lecture des certificats et inspection des sockets.
    pkgs.curl
    pkgs.gawk
    pkgs.iproute2
    pkgs.jq
    pkgs.openssl
    pkgs.util-linux
  ];

  # État non secret des absences observées (grâce avant blocage), écrit
  # atomiquement par scripts/health.sh ; le dossier /var/lib/nixlab est créé
  # par backup.nix.
  systemd.tmpfiles.rules = [
    "f /var/lib/nixlab/health-state.env 0644 root root -"
    # Verrou flock persistant (jamais remplacé) : sérialise les contrôles.
    "f /var/lib/nixlab/health.lock 0644 root root -"
  ];

  # --- Contrôle léger périodique (toutes les 15 min par défaut) ---
  systemd.services.nixlab-health = {
    description = "Contrôle périodique léger de santé NixLab";
    serviceConfig = {
      Type = "oneshot";
      Nice = 10;
      TimeoutStartSec = "3min";
    };
    script = "exec ${healthCli}/bin/nixlab-health";
  };
  systemd.timers.nixlab-health = {
    description = "Minuterie du contrôle périodique léger de santé NixLab";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = cfg.health.schedule;
      # Pas de rattrapage au boot : le premier tick suit la planification et
      # évite un faux échec avant que vault-01 et les sauvegardes soient prêts.
      Persistent = false;
      AccuracySec = "1min";
    };
  };

  # --- Contrôle approfondi hebdomadaire (drill + présence distante) ---
  systemd.services.nixlab-health-deep = {
    description = "Contrôle approfondi hebdomadaire de santé NixLab (drill + archives distantes)";
    serviceConfig = {
      Type = "oneshot";
      Nice = 10;
      TimeoutStartSec = "30min";
    };
    script = "exec ${healthCli}/bin/nixlab-health --deep";
  };
  systemd.timers.nixlab-health-deep = {
    description = "Minuterie hebdomadaire du contrôle approfondi de santé NixLab";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = cfg.health.deepSchedule;
      Persistent = true;
      AccuracySec = "1min";
    };
  };
}
