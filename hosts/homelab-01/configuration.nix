# Configuration de l'hôte NixOS du lab « homelab-01 ».
# Déploiement : scripts/deploy.sh host (depuis /home/admin/nixlab sur l'hôte).
{ config, lib, pkgs, modulesPath, ... }:

let
  cfg = config.nixlab;
in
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

  users.users.${cfg.adminUser} = {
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
  # est déclaré de confiance pour que les conteneurs joignent l'hôte et Internet.
  # Le port UI Incus (nixlab.incusUiPort) est ouvert pour l'interface web du
  # démon (hosts/homelab-01/incus.nix : ui.enable = true).
  networking.nftables.enable = true;
  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ 22 80 443 cfg.incusUiPort ];
    trustedInterfaces = [ cfg.network.bridge ];
    # Désactive le filtrage de chemin inverse strict pour permettre le trafic
    # provenant de sous-réseaux routés (ex. Tailscale subnet router) dont la
    # source (100.x.x.x) n'est pas directement joignable via ens18.
    checkReversePath = false;
  };

  # Caddy reverse proxy sur l'hôte : sert Vaultwarden en HTTPS (port 443)
  # avec un certificat auto-signé (tls internal) pour satisfaire l'API
  # Subtle Crypto du navigateur. Le port 80 redirige vers HTTPS.
  services.caddy = {
    enable = true;
    # L'utilisateur « caddy » (créé par le module) : StateDirectory
    # /var/lib/caddy + ProtectHome gérés par systemd. En « root », le
    # $HOME du système est en lecture seule → Caddy échouait à écrire
    # certificats et locks (mkdir /root/.local: read-only file system),
    # et liait :443 sans CAP_NET_BIND_SERVICE.
    extraConfig = ''
      :80 {
        redir https://{host}{uri} permanent
      }
      :443 {
        tls internal
        reverse_proxy ${config.nixlab.network.vaultIp}:${toString config.nixlab.vaultwardenPort}
      }
    '';
  };

  # Sortie Internet des conteneurs : masquerade natif géré par Incus
  # (ipv4.nat=true sur incusbr0, préseed de hosts/homelab-01/incus.nix).
  # Caddy tourne maintenant sur l'hôte (pas de DNAT nécessaire).
  networking.nat = {
    enable = true;
    externalInterface = "ens18";
  };

  system.stateVersion = "26.11";
}
