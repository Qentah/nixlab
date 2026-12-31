# Script partagé par `addins/kdrive-sync.nix` et `addins/restic.nix` (cible
# kdrive) : crée le fichier d'état rclone kDrive au premier passage.
# - idempotent : ne fait rien si le fichier existe et n'est pas vide ;
# - verrouillé (`flock`) pour éviter deux créations concurrentes ;
# - atomique : écrit un fichier temporaire puis `mv` (jamais de fichier tronqué).
{ pkgs, constants }:
pkgs.writeShellScript "kdrive-state-ensure" ''
  set -euo pipefail
  conf=${constants.kdriveRcloneConfigFile}
  if [ -s "$conf" ]; then exit 0; fi

  exec {lockFd}>${constants.kdriveStateLockFile}
  ${pkgs.util-linux}/bin/flock -x "$lockFd"
  # Re-vérifier une fois le verrou obtenu : un autre service a pu créer le
  # fichier pendant l'attente.
  if [ -s "$conf" ]; then exit 0; fi

  umask 077
  dir=${builtins.dirOf constants.kdriveRcloneConfigFile}
  ${pkgs.coreutils}/bin/install -d -m 700 "$dir"
  tmp="$(${pkgs.coreutils}/bin/mktemp "$dir/.rclone.conf.XXXXXX")"
  trap '${pkgs.coreutils}/bin/rm -f "$tmp"' EXIT

  ${pkgs.coreutils}/bin/install -m 600 ${constants.resticRcloneConfigFile} "$tmp"
  {
    printf '%s\n' ""
    printf '%s\n' '[kdrive-native]'
    printf '%s\n' 'type = kdrive'
    printf '%s\n' 'drive_id = ${constants.kdriveDriveId}'
    printf '%s\n' 'root_folder_id = private'
    printf '%s\n' "token = $(${pkgs.jq}/bin/jq -c . ${constants.kdriveSyncTokenFile})"
  } >> "$tmp"
  ${pkgs.coreutils}/bin/mv -f "$tmp" "$conf"
  trap - EXIT
''
