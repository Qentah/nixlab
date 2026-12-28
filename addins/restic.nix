{ lib, pkgs, ... }:

let
  constants = import ../constants.nix;
  appName = "vaultwarden";
  networkTarget = "network-online.target";
  backupLockFile = "/run/${appName}-backups.lock";
  targets = {
    lan = {
      schedule = "hourly";
      description = "Sauvegarder Vaultwarden vers le LAN";
      pruneOpts = [ "--keep-within 7d" ];
    };
    kdrive = {
      schedule = "daily";
      description = "Sauvegarder Vaultwarden vers kDrive";
      pruneOpts = [ "--keep-last 5" ];
    };
  };
  backupName = remote: "${appName}-${remote}";
  unitName = name: "${name}.service";
  resticService = remote: unitName "restic-backups-${backupName remote}";
  orchestratorName = remote: "${appName}-backups-${remote}";
  vaultwardenBackupService = "backup-${appName}";
in
{
  services.restic.backups = lib.mapAttrs' (
    remote: target:
    lib.nameValuePair (backupName remote) {
      repository = "rclone:${remote}:${appName}";
      rcloneConfigFile = constants.resticRcloneConfigFile;
      passwordFile = constants.resticPasswordFile;
      paths = [ constants.vaultwardenBackupDir ];
      initialize = true;
      timerConfig = null;
      inherit (target) pruneOpts;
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
