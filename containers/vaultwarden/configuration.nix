# Vaultwarden : serveur de mots de passe compatible Bitwarden.
# Jamais exposé sur le LAN : uniquement accessible via le proxy Caddy de
# l'hôte, qui relaie depuis le bridge Incus vers 8222 (voir configuration.nix
# de l'hôte et nixlab.baseDomain).
# Inscriptions fermées par défaut (SIGNUPS_ALLOWED = false) : les comptes se
# créent par l'interface d'administration (invitation) ou, pour le bootstrap
# initial, en activant temporairement SIGNUPS_ALLOWED = true le temps de créer
# les comptes puis en redéployant `deploy.sh configs`.
# Le module Vaultwarden est fourni par nixpkgs (importé par module-list).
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
      # Fermé : pas d'auto-inscription publique. Bootstrap : repasser
      # temporairement à true, créer les comptes, puis redéployer `configs`.
      SIGNUPS_ALLOWED = false;
      # IP réelle du client derrière Caddy : Caddy positionne X-Forwarded-For.
      # IP_HEADER doit correspondre à un en-tête réellement envoyé par le proxy,
      # sinon Vaultwarden journalise « IP_HEADER config seems to be invalid ».
      IP_HEADER = "X-Forwarded-For";
      # Caddy (hôte) est le seul proxy de confiance vu depuis l'instance : sa
      # source réelle sur le bridge est la passerelle nixlab.network.gateway.
      # Ne pas faire confiance à tout le /24 ni à 127.0.0.1 (aucun proxy local).
      TRUSTED_PROXIES = "${cfg.network.gateway}";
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

  # Pare-feu : SSH (22) et Vaultwarden (8222) ne sont joignables que depuis
  # l'hôte, adresse source réelle de Caddy, de `nix copy` et des contrôles
  # `verify` sur le bridge (nixlab.network.gateway). Le port 8222 n'est pas
  # exposé sur le LAN externe (aucun DNAT hôte) ; aucun autre conteneur du
  # bridge ne peut atteindre ces ports. Le trafic sortant (DNS vers la
  # passerelle, DHCP) n'est pas filtré ; les réponses sont acceptées par
  # conntrack.
  #
  # `extraInputRules` (types.lines) n'existe que pour le backend nftables et
  # est ajouté à la chaîne input-allow. Les ports ne doivent PAS figurer dans
  # `allowedTCPPorts` : ils y seraient acceptés pour toutes les sources avant
  # ces règles. Le module OpenSSH ajoute 22 à `allowedTCPPorts` par défaut,
  # d'où `openFirewall = false`.
  networking.nftables.enable = true;
  services.openssh.openFirewall = false;
  networking.firewall = {
    allowedTCPPorts = [ ];
    extraInputRules = ''
      ip saddr ${cfg.network.gateway} tcp dport { 22, ${toString cfg.vaultwardenPort} } accept
    '';
  };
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
