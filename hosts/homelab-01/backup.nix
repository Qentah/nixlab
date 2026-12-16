# Sauvegardes de Vaultwarden :
# - snapshot froid horaire local du volume Btrfs (service arrêté, snapshot COW,
#   service redémarré) — rétention cf. nixlab.backup.localKeep (168 = 7 j × 24 h) ;
# - export complet quotidien chiffré (age) du dernier snapshot vers le stockage
#   LAN (SMB3/FTP via rclone, rétention nixlab.backup.lanKeep = 7) et le WebDAV
#   distant (rétention nixlab.backup.webdavKeep = 2).
# Les constantes viennent de nixlab.* (modules/common.nix) ; les cibles et le
# destinataire (clé publique SSH de l'opérateur ou clé age) vivent hors store
# dans /etc/nixlab/backup.env et la configuration rclone dans
# /etc/nixlab/rclone.conf (0600, créés vides au boot, remplis par deploy.sh host
# depuis ~/.config/nixlab/ sur l'hôte).
{ config, lib, pkgs, ... }:

let
  cfg = config.nixlab;

  # Dépendances de l'outil de sauvegarde (placées dans le PATH du wrapper).
  backupDeps = with pkgs; [
    age
    coreutils
    curl
    findutils
    gawk
    gnugrep
    gnutar
    incus
    jq
    rclone
    sqlite
    zstd
  ];

  # CLI unique « nixlab-vault-backup » : les constantes du flake (nixlab.*)
  # sont injectées en variables d'environnement, puis les scripts du dépôt
  # (lib.sh + backup.sh) sont sourcés. Aucune valeur recopiée ; les unités
  # systemd sont autonomes (pas de dépendance au clone à l'exécution, pas de
  # « nix eval » au moment du timer).
  backupCli = pkgs.writeScriptBin "nixlab-vault-backup" ''
    #!${pkgs.bash}/bin/bash
    set -euo pipefail
    export PATH=${lib.makeBinPath backupDeps}:$PATH
    export NIXLAB_BACKUP_PACKAGED=1
    export POOL=${lib.escapeShellArg cfg.image.pool}
    export VOLUME_NAME=${lib.escapeShellArg cfg.image.volume}
    export VAULT_INSTANCE=${lib.escapeShellArg cfg.instances.vault}
    export VAULT_IP=${lib.escapeShellArg cfg.network.vaultIp}
    export VAULTWARDEN_PORT=${toString cfg.vaultwardenPort}
    export SNAPSHOT_PREFIX=${lib.escapeShellArg cfg.backup.snapshotPrefix}
    export FULL_PREFIX=${lib.escapeShellArg cfg.backup.fullPrefix}
    export LOCAL_KEEP=${toString cfg.backup.localKeep}
    export LAN_KEEP=${toString cfg.backup.lanKeep}
    export WEBDAV_KEEP=${toString cfg.backup.webdavKeep}
    export MAX_SNAPSHOT_AGE=${toString cfg.backup.maxSnapshotAgeSeconds}
    export MAX_ARCHIVE_AGE=${toString cfg.backup.maxArchiveAgeSeconds}
    source ${../../scripts/lib.sh}
    source ${../../scripts/backup.sh}
    nixlab_backup_main "$@"
  '';
in
{
  # L'outil de sauvegarde est exposé en commande système (opérateur : sudo
  # nixlab-vault-backup …). rclone/age/zstd sont installés pour les procédures
  # de restauration manuelles hors site.
  environment.systemPackages = [
    backupCli
    pkgs.age
    pkgs.rclone
    pkgs.zstd
  ];

  # Fichiers de configuration hors store (jamais dans Git ni le store Nix) :
  # tmpfiles les crée vides en 0600 au boot ; deploy.sh host les remplit
  # depuis ~/.config/nixlab/ s'ils existent. scripts/backup.sh les lit.
  systemd.tmpfiles.rules = [
    "d /etc/nixlab 0700 root root -"
    "f /etc/nixlab/backup.env 0600 root root -"
    "f /etc/nixlab/rclone.conf 0600 root root -"
    # Clé PUBLIQUE SSH de l'opérateur (destinataire age), provisionnée hors dépôt.
    "f /etc/nixlab/age-recipient.pub 0644 root root -"
    # État non secret des derniers succès (lu par deploy.sh verify).
    "d /var/lib/nixlab 0755 root root -"
    "f /var/lib/nixlab/backup-state.env 0644 root root -"
  ];

  # --- Snapshot froid horaire local (Btrfs COW) ---
  systemd.services.nixlab-vault-snapshot = {
    description = "Snapshot froid horaire du volume Vaultwarden (Btrfs COW)";
    serviceConfig = {
      Type = "oneshot";
      Nice = 10;
    };
    script = "exec ${backupCli}/bin/nixlab-vault-backup snapshot";
  };
  systemd.timers.nixlab-vault-snapshot = {
    description = "Minuterie horaire du snapshot froid Vaultwarden";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      Persistent = true;
      AccuracySec = "1min";
    };
  };

  # --- Export complet quotidien chiffré (LAN + WebDAV) ---
  systemd.services.nixlab-vault-export = {
    description = "Export complet quotidien chiffré de Vaultwarden (LAN + WebDAV)";
    serviceConfig = {
      Type = "oneshot";
      Nice = 10;
    };
    script = "exec ${backupCli}/bin/nixlab-vault-backup export-daily";
  };
  systemd.timers.nixlab-vault-export = {
    description = "Minuterie quotidienne de l'export complet Vaultwarden";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = cfg.backup.dailySchedule;
      Persistent = true;
      AccuracySec = "1min";
    };
  };
}
