{ lib, pkgs, ... }:

let
  constants = import ../constants.nix;

  rclone = lib.getExe pkgs.rclone;
  # Création verrouillée et atomique du fichier d'état partagé avec restic.
  ensureState = import ../lib/kdrive-state.nix { inherit pkgs constants; };
  # Plafond de suppressions par passage, en nombre de fichiers.
  maxDelete = 100;
in
{
  environment.systemPackages = [ pkgs.rclone ];

  systemd.services.kdrive-sync = {
    description = "Synchroniser kDrive vers le stockage SMB du LAN";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];

    # Fichier d'état partagé avec restic (cible kdrive) : un seul refresh OAuth.
    # Créé au premier passage par le script partagé (idempotent, verrouillé,
    # atomique) ; rclone peut ensuite réécrire son refresh token dans ce
    # fichier d'état hors du dépôt.
    preStart = "${ensureState}";

    unitConfig.OnFailure = [ "telegram-failure@kdrive-sync.service" ];
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "kdrive-sync";
      StateDirectoryMode = "0700";
    };

    script = ''
      exec ${rclone} --config ${constants.kdriveRcloneConfigFile} sync \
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
