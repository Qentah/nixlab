# Vaultwarden : serveur de mots de passe compatible Bitwarden.
# Jamais exposé sur le LAN : uniquement accessible via le proxy Caddy de
# l'hôte, qui relaie depuis le bridge Incus vers 8222 (voir configuration.nix
# de l'hôte et nixlab.baseDomain).
# Inscriptions ouvertes (SIGNUPS_ALLOWED = true) pour permettre la création
# de comptes et la connexion. Les comptes peuvent aussi être créés par l'admin
# via l'interface d'administration.
# Le module Vaultwarden est injecté par le flake (vaultwardenModule).
{ config, ... }:

let
  cfg = config.nixlab;
in
{
  services.vaultwarden = {
    enable = true;

    # Variables injectées dans l'environnement du service (TYPE=str/bool/int).
    config = {
      ROCKET_ADDRESS = "0.0.0.0";
      ROCKET_PORT = cfg.vaultwardenPort;
      # URL publique annoncée aux clients. Le port public mène à Caddy ; le
      # port Vaultwarden 8222 reste uniquement interne au bridge Incus.
      DOMAIN = "https://vault.${cfg.baseDomain}:${toString cfg.vaultPublicPort}";
      SIGNUPS_ALLOWED = true;
      # IP réelle du client derrière Caddy : Caddy positionne X-Forwarded-For.
      # IP_HEADER doit correspondre à un en-tête réellement envoyé par le proxy,
      # sinon Vaultwarden journalise « IP_HEADER config seems to be invalid ».
      IP_HEADER = "X-Forwarded-For";
      # Caddy (hôte) est le seul proxy de confiance vu depuis l'instance.
      TRUSTED_PROXIES = "127.0.0.1,10.20.10.1,10.20.10.0/24";
      # Pas de SMTP dans le lab : invitations par l'UI admin uniquement.
      SMTP_HOST = null;
      ROCKET_LOG = "warn";
    };

    # Fichier d'environnement additionnel (secret hors du dépôt et du nix store),
    # généré sur l hôte puis distribué par deploy.sh avant le démarrage.
    environmentFile = [ "/etc/nixlab/vaultwarden.env" ];
  };

  # Le fichier d'environnement doit exister avant le démarrage du service
  # (EnvironmentFile sans préfixe "-" => absence = échec au démarrage).
  # tmpfiles le crée vide au boot ; deploy.sh y pousse ensuite les secrets
  # réels via `incus file push` avant le premier switch de configuration.
  systemd.tmpfiles.rules = [
    "d /etc/nixlab 0700 root root -"
    "f /etc/nixlab/vaultwarden.env 0600 root root -"
  ];

  # Firewall : autoriser SSH (22) et Vaultwarden (8222) depuis le pont Incus.
  # Le port 8222 n'est pas exposé sur le LAN externe (pas de DNAT hôte),
  # mais doit être joignable par Caddy (qui tourne sur l'hôte, Via le bridge
  # Incus — nixlab.network.vaultIp) et par l'hôte pour les tests.
  networking.firewall.allowedTCPPorts = [ 22 cfg.vaultwardenPort ];
  networking.useDHCP = false;
  networking.useNetworkd = true;
  # resolved (tiré par systemd-networkd) gère /etc/resolv.conf ; impossible de
  # binder le resolv.conf de l'hôte en même temps (assertion module resolved).
  networking.useHostResolvConf = false;
  systemd.network.enable = true;
  systemd.network.networks."10-lan" = {
    matchConfig.Name = "eth0";
    networkConfig = {
      Address = [ "${cfg.network.vaultIp}/${toString cfg.network.prefixLength}" ];
      Gateway = cfg.network.gateway;
      # Le dnsmasq du pont Incus (passerelle) est le DNS que le DHCP du pont
      # distribue : aucune adresse DNS n'est codée en dur.
      DNS = [ cfg.network.gateway ];
    };
  };

  system.stateVersion = "26.11";
}
