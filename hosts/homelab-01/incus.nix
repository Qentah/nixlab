# Service Incus de l'hôte : démon, utilisateur admin, et preseed idempotent
# qui crée le bridge (NAT), le pool de stockage et le profil par défaut
# (nic sur le bridge + disque racine). Les valeurs (nom du bridge, adresse du
# bridge, pool, port UI) viennent de nixlab.* (modules/common.nix) — ne pas
# les recopier ici.
{ config, lib, pkgs, modulesPath, ... }:

let
  cfg = config.nixlab;
in
{
  imports = [
    "${modulesPath}/virtualisation/incus.nix"
  ];

  virtualisation.incus = {
    enable = true;
    # Interface web Incus sur le listener HTTPS du démon, bindée sur un port
    # TCP (nixlab.incusUiPort) pour être joignable depuis le LAN : le démon
    # n'écoute sinon que son socket UNIX local. Le port est ouvert dans le
    # pare-feu hôte (configuration.nix). NOTE : cela expose aussi l'API REST
    # Incus sur ces interfaces — à garder hors des réseaux non fiables.
    ui.enable = true;

    preseed = {
      config = {
        "core.https_address" = "0.0.0.0:${toString cfg.incusUiPort}";
      };

      networks = [
        {
          name = cfg.network.bridge;
          type = "bridge";
          config = {
            "ipv4.address" = "${cfg.network.gateway}/${toString cfg.network.prefixLength}";
            "ipv4.nat" = "true";
          };
        }
      ];

      storage_pools = [
        {
          name = cfg.image.pool;
          driver = "dir";
          config = {
            source = "/var/lib/incus/storage-pools/${cfg.image.pool}";
          };
        }
      ];

      profiles = [
        {
          # « default » : nom sémantique du profil par défaut Incus, distinct
          # du nom du pool de stockage (cfg.image.pool).
          name = "default";
          devices = {
            eth0 = {
              name = "eth0";
              network = cfg.network.bridge;
              type = "nic";
            };
            root = {
              path = "/";
              pool = cfg.image.pool;
              size = "35GiB";
              type = "disk";
            };
          };
        }
      ];
    };
  };

  # Le module Incus exige nftables activé ; le pare-feu hôte le laisse faire
  # (voir configuration.nix : firewall activé, incusbr0 en interface de confiance).
}
