# Configuration de l'hôte NixOS du lab « homelab-01 ».
# Déploiement : scripts/deploy.sh host (depuis /home/admin/nixlab sur l'hôte).
{ config, lib, pkgs, modulesPath, ... }:

{
  imports = [
    ./hardware-configuration.nix
    ./networking.nix
    ./incus.nix
  ];

  boot.loader.grub = {
    enable = true;
    device = "/dev/sda";
    useOSProber = true;
  };

  networking.hostName = "homelab-01";

  time.timeZone = "Europe/Paris";

  i18n.defaultLocale = "fr_FR.UTF-8";
  i18n.extraLocaleSettings = {
    LC_ADDRESS = "fr_FR.UTF-8";
    LC_IDENTIFICATION = "fr_FR.UTF-8";
    LC_MEASUREMENT = "fr_FR.UTF-8";
    LC_MONETARY = "fr_FR.UTF-8";
    LC_NAME = "fr_FR.UTF-8";
    LC_NUMERIC = "fr_FR.UTF-8";
    LC_PAPER = "fr_FR.UTF-8";
    LC_TELEPHONE = "fr_FR.UTF-8";
    LC_TIME = "fr_FR.UTF-8";
  };

  console.keyMap = "fr";
  services.xserver.xkb.layout = "fr";

  users.users.admin = {
    isNormalUser = true;
    description = "Administrateur du lab";
    extraGroups = [ "networkmanager" "wheel" "incus-admin" ];
    # Mot de passe défini manuellement sur l'hôte existant (« passwd admin »).
    # Pour une installation neuve, le définir ici avant le premier switch.
  };

  nix.settings = {
    experimental-features = [ "nix-command" "flakes" ];
  };

  nixpkgs.config.allowUnfree = true;

  services.openssh = {
    enable = true;
    settings.PasswordAuthentication = lib.mkDefault true;
  };

  environment.systemPackages = with pkgs; [
    git
    age
    sops
    jq
  ];

  # Le pare-feu n'accepte SSH/HTTP/HTTPS que depuis le LAN ; le bridge Incus
  # est déclaré de confiance pour que les conteneurs joignent l'hôte et Internet
  # (NAT géré par Incus, pas par le pare-feu hôte).
  networking.nftables.enable = true;
  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ 22 80 443 ];
    trustedInterfaces = [ "incusbr0" ];
  };

  system.stateVersion = "26.11";
}
