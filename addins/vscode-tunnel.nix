{ pkgs, lib, ... }:

let
  constants = import ../constants.nix;
in
{
  # vscode-fhs s'appuie sur le paquet VS Code non libre (wrapper « code » + « vscode »).
  nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [ "vscode" "code" ];

  environment.systemPackages = [ pkgs.vscode-fhs ];

  systemd.services.vscode-tunnel = {
    description = "Tunnel VS Code Remote Tunnels (GitHub)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      User = "admin";
      Group = "users";
      WorkingDirectory = "/home/admin";
      # Le serveur VS Code hérite du PATH : sans le profil système, ses extensions
      # (Git, Nix…) et terminaux ne trouvent pas git, nix, etc.
      Environment = [
        "HOME=/home/admin"
        "PATH=/run/current-system/sw/bin:/run/wrappers/bin:/home/admin/.nix-profile/bin:/home/admin/.local/state/nix/profile/bin:/etc/profiles/per-user/admin/bin:/nix/var/nix/profiles/default/bin"
      ];
      ExecStart = "${pkgs.vscode-fhs}/bin/code tunnel --accept-server-license-terms --name ${constants.hostname} --no-sleep";
      Restart = "always";
      RestartSec = 5;
    };
  };
}
