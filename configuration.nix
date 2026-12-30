{ config, pkgs, ... }:

let
  constants = import ./constants.nix;
in
{
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.systemd-boot.configurationLimit = 5;

  networking = {
    hostName = constants.hostname;
    useDHCP = true;
    firewall.enable = true;
  };

  time.timeZone = "Europe/Paris";
  i18n.defaultLocale = "fr_FR.UTF-8";

  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  # Un seul build à la fois et au plus 2 cœurs par build : évite les pics de RAM
  # quand Nix doit réellement compiler (les substituts restent utilisés d'abord).
  nix.settings.max-jobs = 1;
  nix.settings.cores = 2;

  # Ramasse-miettes hebdomadaire : seul mécanisme de collecte du store.
  # La suppression des générations est confiée à nixlab-prune-generations.
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };

  # Garde-fou : le daemon (et donc tous les builds) ne peut plus affamer la VM.
  systemd.services.nix-daemon.serviceConfig = {
    MemoryAccounting = true;
    MemoryHigh = "3G";
    MemoryMax = "4G";
    MemorySwapMax = "4G";
    OOMPolicy = "continue";
  };

  # Après chaque bascule, ne garder que les 5 dernières générations système.
  # Seule la suppression des générations est faite ici ; la collecte du store
  # reste confiée au nix.gc hebdomadaire ci-dessus (séparation des rôles).
  systemd.services.nixlab-prune-generations = {
    description = "Purge des générations NixOS au-delà des cinq dernières";
    wantedBy = [ "multi-user.target" ];
    serviceConfig.Type = "oneshot";
    script = ''
      ${config.nix.package}/bin/nix-env --profile /nix/var/nix/profiles/system --delete-generations +5
    '';
  };

  systemd.paths.nixlab-prune-generations = {
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathChanged = "/run/current-system";
  };

  # 4 Gio de swap disque pour absorber les builds Nix lourds (OpenClaw).
  # Le service mkswap compare cette taille au fichier existant à chaque boot :
  # elle doit correspondre à /var/lib/swapfile (4096 Mio).
  swapDevices = [
    {
      device = "/var/lib/swapfile";
      size = 4 * 1024;
    }
  ];

  services.openssh = {
    enable = true;
    # Le port 22 n'est plus ouvert à tous : voir les règles firewall ci-dessous.
    openFirewall = false;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
      PermitEmptyPasswords = false;
      AllowUsers = [ "admin" ];
    };
  };

  # SSH limité à l'interface Tailscale et à l'interface LAN (ens18, qui prend
  # son adresse par DHCP : le sous-réseau attribué n'a pas d'importance).
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ 22 ];
  networking.firewall.interfaces.ens18.allowedTCPPorts = [ 22 ];

  programs.git.enable = true;

  # Outils d'exploitation absents du PATH par défaut de la VM :
  # restauration manuelle Restic et lecture JSON.
  environment.systemPackages = [ pkgs.restic pkgs.jq ];

  users.users.admin = {
    isNormalUser = true;
    # Groupe users en lecture : openclaw peut lire le code de ~/nixlab (secrets/ reste 700).
    homeMode = "750";
    extraGroups = [ "wheel" ];
  };

  # Rebuild sans mot de passe : admin est déjà administrateur système.
  security.sudo.extraRules = [
    {
      users = [ "admin" ];
      commands = [
        {
          command = "/run/current-system/sw/bin/nixos-rebuild";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];

  system.stateVersion = "26.11";
}
