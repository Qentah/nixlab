# Socle commun des conteneurs Incus NixLab : utilisateur admin par clé SSH,
# sudo sans mot de passe limité à admin, Nix avec flakes, paquets de base.
# L'accès SSH root direct est désactivé : administration via admin + sudo, ou
# `incus exec` depuis l'hôte.
# Les adresses IP statiques sont fixées par les configs spécifiques (containers/*).
{ config, lib, pkgs, ... }:

let
  cfg = config.nixlab;
  sshPublicKeyFile = builtins.getEnv "NIXLAB_CONTAINER_SSH_PUBLIC_KEY_FILE";
  sshPublicKeys =
    if sshPublicKeyFile == "" then
      throw "NIXLAB_CONTAINER_SSH_PUBLIC_KEY_FILE doit désigner les clés publiques SSH locales (évaluation avec --impure)"
    else
      lib.filter (key: key != "") (
        map (key: lib.removeSuffix "\r" key)
          (lib.splitString "\n" (builtins.readFile sshPublicKeyFile))
      );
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
  # Aucune clé SSH n'est installée pour root : voir PermitRootLogin ci-dessous.
  users.users.${cfg.adminUser} = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    openssh.authorizedKeys.keys = sshPublicKeys;
  };

  # admin n'a pas de mot de passe (SSH par clé uniquement) : sudo doit donc
  # s'exécuter sans mot de passe pour administrer le conteneur. Le NOPASSWD
  # est restreint à l'utilisateur admin (seul membre de wheel) ; quiconque
  # obtient sa clé SSH obtient de fait root. Risque accepté faute de secret
  # local à demander ; il est encadré par la suppression de l'accès SSH root
  # direct et, pour vault-01, par le pare-feu limité à la source de l'hôte.
  security.sudo.extraConfig = "${cfg.adminUser} ALL=(ALL:ALL) NOPASSWD: ALL";

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = lib.mkDefault false;
      KbdInteractiveAuthentication = false;
      # Plus de connexion SSH root directe : l'administration passe par admin
      # (clé SSH) + sudo, ou par `incus exec` depuis l'hôte. mkDefault autorise
      # une surcharge locale non versionnée en cas de besoin de secours.
      PermitRootLogin = lib.mkDefault "no";
    };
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
