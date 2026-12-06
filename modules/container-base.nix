# Socle commun des conteneurs Incus NixLab : utilisateur admin par clé SSH,
# sudo sans mot de passe (lab), Nix avec flakes, agent Incus, paquets de base.
# Les adresses IP statiques sont fixées par les configs spécifiques (containers/*/).
{ config, lib, pkgs, ... }:

let
  cfg = config.nixlab;

  # Clé publique SSH de l'opérateur (voir .ssh/connections.conf sur l'hôte).
  sshPubKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBikcQgVrBUC6XKpXm5JohbyCqkQsrCFQDNy/UdaAKJ1 admin@homelab-01";
in
{
  # Le service register-nix-paths (injecté par lxc-container.nix) charge le
  # NAR poussé sur /nix-path-registration au premier démarrage de l'instance.

  # Agent Incus : permet `incus exec`, la remontée d'IP dans `incus list`
  # et l'arrêt propre depuis l'hôte.
  virtualisation.incus.agent.enable = true;

  # --- Utilisateur administrateur (SSH clé uniquement, sudo NOPASSWD) ---
  users.users.${cfg.adminUser} = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    openssh.authorizedKeys.keys = [ sshPubKey ];
  };

  users.users.root.openssh.authorizedKeys.keys = [ sshPubKey ];

  security.sudo.extraConfig = "%wheel ALL=(ALL:ALL) NOPASSWD: ALL";

  services.openssh = {
    enable = true;
    settings.PasswordAuthentication = lib.mkDefault false;
    settings.KbdInteractiveAuthentication = false;
  };

  nix.settings = {
    experimental-features = [ "nix-command" "flakes" ];
    trusted-users = [ "root" cfg.adminUser ];
  };

  # En conteneur LXC/Incus, les namespaces noyau (user/mount) exigés par le
  # sandbox Nix sont indisponibles : le service nix-channel-init (canal
  # embarqué, via lxc-container.nix) échouait sur « this system does not
  # support the kernel namespaces ». L'option nixpkgs 26.11 désactive le
  # sandbox pour cette seule initialisation. Le reste du lab ne compile
  # jamais dans les conteneurs (clôture poussée par l'hôte via `nix copy`).
  system.installer.channel.disableSandbox = true;

  # Outils utiles pour l'exploitation des instances.
  environment.systemPackages = with pkgs; [
    git
    curl
    jq
    age
  ];

  system.stateVersion = "26.11";
}
