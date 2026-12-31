{ lib, pkgs, ... }:

let
  constants = import ../constants.nix;
  appName = "vaultwarden";
  networkTarget = "network-online.target";
  backupLockFile = "/run/${appName}-backups.lock";

  # Fichier d'état partagé avec kdrive-sync (un seul refresh OAuth kDrive).
  # Créé au runtime par le script partagé (idempotent, verrouillé, atomique) ;
  # le contenu du jeton n'est jamais interpolé dans le store.
  kdriveConf = constants.kdriveRcloneConfigFile;
  ensureState = import ../lib/kdrive-state.nix { inherit pkgs constants; };
  kdrivePreStart = "${ensureState}";

  targets = {
    lan = {
      schedule = "hourly";
      description = "Sauvegarder Vaultwarden vers le LAN";
      pruneOpts = [ "--keep-within 7d" ];
      repository = "rclone:lan:${appName}";
      rcloneConfigFile = constants.resticRcloneConfigFile;
    };
    kdrive = {
      schedule = "daily";
      description = "Sauvegarder Vaultwarden vers kDrive";
      pruneOpts = [ "--keep-last 5" ];
      repository = "rclone:kdrive-native:Backup/lab/${appName}";
      rcloneConfigFile = kdriveConf;
      preStart = kdrivePreStart;
    };
  };
  backupName = remote: "${appName}-${remote}";
  unitName = name: "${name}.service";
  resticUnit = remote: "restic-backups-${backupName remote}";
  resticService = remote: unitName (resticUnit remote);
  orchestratorName = remote: "${appName}-backups-${remote}";
  vaultwardenBackupService = "backup-${appName}";
in
{
  services.restic.backups = lib.mapAttrs' (
    remote: target:
    lib.nameValuePair (backupName remote) {
      inherit (target) repository rcloneConfigFile pruneOpts;
      passwordFile = constants.resticPasswordFile;
      paths = [ constants.vaultwardenBackupDir ];
      initialize = true;
      timerConfig = null;
    }
  ) targets;

  # Une seule copie locale à la fois, avant les lectures des dépôts Restic.
  systemd.services =
    lib.mapAttrs' (
      remote: target:
      lib.nameValuePair (orchestratorName remote) {
        inherit (target) description;
        wants = [ networkTarget ];
        after = [ networkTarget ];
        unitConfig.OnFailure = [ "telegram-failure@${orchestratorName remote}.service" ];
        serviceConfig = {
          Type = "oneshot";
        };
        script = ''
          set -euo pipefail
          exec {lockFd}>${backupLockFile}
          ${pkgs.util-linux}/bin/flock -x "$lockFd"
          ${pkgs.systemd}/bin/systemctl start ${unitName vaultwardenBackupService}
          ${pkgs.systemd}/bin/systemctl start ${resticService remote}
        '';
      }
    ) targets
    # mkBefore : créer le fichier d'état avant le `restic cat config` que le
    # module NixOS ajoute dans le même preStart.
    // lib.mapAttrs' (
      remote: target:
      lib.nameValuePair (resticUnit remote) {
        preStart = lib.mkBefore target.preStart;
      }
    ) (lib.filterAttrs (_: target: target ? preStart) targets)
    // {
      # Le timer amont réécrirait la copie locale pendant les lectures Restic.
      ${vaultwardenBackupService}.wantedBy = lib.mkForce [ ];
    };

  # Démarrage manuel des sauvegardes sans mot de passe.
  security.sudo.extraRules = [
    {
      users = [ "admin" ];
      commands = lib.mapAttrsToList (
        remote: _:
        {
          command = "/run/current-system/sw/bin/systemctl start ${orchestratorName remote}.service";
          options = [ "NOPASSWD" ];
        }
      ) targets;
    }
  ];

  systemd.timers =
    lib.mapAttrs' (
      remote: target:
      lib.nameValuePair (orchestratorName remote) {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = target.schedule;
          Persistent = true;
        };
      }
    ) targets
    // {
      ${vaultwardenBackupService}.wantedBy = lib.mkForce [ ];
    };
}
