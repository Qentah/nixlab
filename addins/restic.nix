{ lib, pkgs, ... }:

let
  constants = import ../constants.nix;
  retention = {
    lan = [ "--keep-within 7d" ];
    kdrive = [ "--keep-last 1" ];
  };
  resticUnits = lib.concatMapStringsSep " " (
    remote: "restic-backups-vaultwarden-${remote}.service"
  ) (builtins.attrNames retention);
in
{
  services.restic.backups = lib.mapAttrs' (
    remote: pruneOpts:
    let
      name = "vaultwarden-${remote}";
    in
    lib.nameValuePair name {
      repository = "rclone:${remote}:vaultwarden";
      rcloneConfigFile = constants.resticRcloneConfigFile;
      passwordFile = constants.resticPasswordFile;
      paths = [ constants.vaultwardenBackupDir ];
      initialize = true;
      timerConfig = null;
      inherit pruneOpts;
    }
  ) retention;

  # Une seule copie locale avant les lectures concurrentes des deux dépôts Restic.
  systemd.services.vaultwarden-backups = {
    description = "Sauvegarder Vaultwarden vers le LAN et kDrive";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    serviceConfig.Type = "oneshot";
    script = ''
      set -euo pipefail
      ${pkgs.systemd}/bin/systemctl start backup-vaultwarden.service
      ${pkgs.systemd}/bin/systemctl start ${resticUnits}
    '';
  };

  systemd.timers.vaultwarden-backups = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
    };
  };

  # Le timer amont réécrirait la copie locale pendant les lectures Restic.
  systemd.services.backup-vaultwarden.wantedBy = lib.mkForce [ ];
  systemd.timers.backup-vaultwarden.wantedBy = lib.mkForce [ ];
}
