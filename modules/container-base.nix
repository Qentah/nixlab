# Socle commun des conteneurs Incus NixLab : utilisateur admin par clé SSH,
# sudo sans mot de passe (lab), Nix avec flakes, paquets de base.
# Les adresses IP statiques sont fixées par les configs spécifiques (containers/*).
{ config, lib, pkgs, ... }:

let
  cfg = config.nixlab;

  # Clé publique SSH de l'opérateur (voir .ssh/connections.conf sur l'hôte).
  sshPubKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBikcQgVrBUC6XKpXm5JohbyCqkQsrCFQDNy/UdaAKJ1 admin@homelab-01";
in
{
  # Le service register-nix-paths (injecté par lxc-container.nix) charge le
  # NAR poussé sur /nix-path-registration au premier démarrage de l'instance.

  # Pas d'agent Incus invité dans les conteneurs : le module nixpkgs
  # incus-agent.nix pose un service dont le loader (incus-agent-setup)
  # attend un partage 9p ou un cdrom — des disques réservés aux VM. En
  # conteneur LXC ils n'existent pas → « Couldn't mount 9p or cdrom » à
  # chaque boot → start-limit-hit → instance en « degraded ». C'est aussi
  # inutile : incusd (côté hôte) couvre tout pour les conteneurs —
  # `incus exec`, `incus file push`, IP remontée dans `incus list`, arrêt
  # et redémarrage propres (vérifié empiriquement agent à l'arrêt).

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
    sqlite
  ];

  system.stateVersion = "26.11";
}
