{ pkgs, lib, ... }:

let
  constants = import ../constants.nix;
in
{
  # VS Code n'est pas libre : autoriser uniquement le wrapper « code » et « vscode ».
  nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [ "vscode" "code" ];

  # Le tunnel tourne hors FHS (pour que sudo fonctionne dans le terminal).
  # nix-ld permet au serveur VS Code téléchargé de tourner quand même.
  programs.nix-ld.enable = true;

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
      # Utiliser le paquet brut pour que le tunnel n'hérite pas du sandbox
      # Bubblewrap/NoNewPrivs de vscode-fhs. Les terminaux distants peuvent
      # ainsi lancer sudo après l'authentification normale.
      ExecStart = "${pkgs.vscode}/bin/code tunnel --accept-server-license-terms --name ${constants.hostname} --no-sleep";
      Restart = "always";
      RestartSec = 5;
    };
  };
}
