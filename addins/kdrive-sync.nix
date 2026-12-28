{ lib, pkgs, ... }:

let
  constants = import ../constants.nix;

  rclone = lib.getExe pkgs.rclone;
  configFile = "/var/lib/kdrive-sync/rclone.conf";
  # Plafond de suppressions par passage, en nombre de fichiers.
  maxDelete = 100;
in
{
  environment.systemPackages = [ pkgs.rclone ];

  systemd.services.kdrive-sync = {
    description = "Synchroniser kDrive vers le stockage SMB du LAN";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    path = [ pkgs.coreutils pkgs.jq ];

    # Au premier passage seulement : réutilise les remotes LAN de la config
    # Restic, puis ajoute le remote kDrive natif. Rclone doit ensuite pouvoir
    # réécrire son refresh token dans ce fichier d'état hors du dépôt.
    preStart = ''
      umask 077
      conf=${configFile}
      if [ -s "$conf" ]; then exit 0; fi

      install -m 600 ${constants.resticRcloneConfigFile} "$conf"
      {
        printf '%s\n' ""
        printf '%s\n' '[kdrive-native]'
        printf '%s\n' 'type = kdrive'
        printf '%s\n' 'drive_id = ${constants.kdriveDriveId}'
        printf '%s\n' 'root_folder_id = private'
        printf '%s\n' "token = $(jq -c . ${constants.kdriveSyncTokenFile})"
      } >> "$conf"
    '';

    unitConfig.OnFailure = [ "telegram-failure@kdrive-sync.service" ];
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "kdrive-sync";
      StateDirectoryMode = "0700";
    };

    script = ''
      exec ${rclone} --config ${configFile} sync \
        --create-empty-src-dirs \
        --max-delete ${toString maxDelete} \
        kdrive-native: lan-storage:Files/Sync/kdrive/
    '';
  };

  systemd.timers.kdrive-sync = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:00,15,30,45:00";
      AccuracySec = "1s";
      # Ne pas rejouer immédiatement un créneau manqué après la fin d'un run.
      DeferReactivation = true;
    };
  };
}
