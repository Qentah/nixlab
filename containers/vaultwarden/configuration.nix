# Vaultwarden : serveur de mots de passe compatible Bitwarden.
# Jamais exposé sur le LAN : uniquement accessible via le proxy Caddy de
# l'hôte, qui relaie depuis le bridge Incus vers 8222 (voir configuration.nix
# de l'hôte et nixlab.publicUrl).
# Inscriptions fermées (SIGNUPS_ALLOWED = false) ; les comptes sont créés
# par l'admin via l interface d administration.
# Le module Vaultwarden est injecté par le flake (vaultwardenModule).
{ config, lib, ... }:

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
      # URL publique annoncée aux clients (derrière le proxy Caddy de l'hôte).
      # Valeur centrale : nixlab.publicUrl (défaut dérivé via lib.mkDefault).
      DOMAIN = cfg.publicUrl;
      SIGNUPS_ALLOWED = false;
      # Pas de SMTP dans le lab : invitations par l'UI admin uniquement.
      SMTP_HOST = null;
      ROCKET_LOG = "warn";
    };

    # Fichier d'environnement additionnel (secrets hors du nix store),
    # créé par deploy.sh avant le premier démarrage : ADMIN_TOKEN, etc.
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
      DNS = cfg.network.dnsServers;
    };
  };

  system.stateVersion = "26.11";
}
