# Proxy inverse Caddy : écoute sur :80/:443 dans le bridge Incus et relaie
# vers Vaultwarden. Jamais exposé directement sur le LAN (voir host firewall).
# Le module Caddy est injecté par le flake (caddyModule) : `pkgs` n'est pas
# accessible ici sans récursion d'évaluation.
{ config, lib, ... }:

let
  cfg = config.nixlab;
in
{
  nixlab.domain = "caddy.lab.localhost";

  services.caddy = {
    enable = true;
    # Pas de CapabilityBoundingSet CAP_NET_BIND_SERVICE dans le module : liaison
    # sur :80 en utilisateur root pour ce lab (à durcir plus tard avec un
    # socket proxy ou sysctl net.ipv4.ip_unprivileged_port_start).
    user = "root";
    # extraConfig est injecté tel quel dans le Caddyfile final.
    extraConfig = ''
      :80 {
        reverse_proxy ${cfg.network.vaultIp}:8222
      }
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
      Address = [ "${cfg.network.caddyIp}/${toString cfg.network.prefixLength}" ];
      Gateway = cfg.network.gateway;
      DNS = cfg.network.dnsServers;
    };
  };

  system.stateVersion = "26.11";
}
