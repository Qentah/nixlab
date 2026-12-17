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
    # Interface web Incus : activée, mais le démon n'écoute que sur le loopback
    # (core.https_address = 127.0.0.1). L'exposition externe se fait via Caddy
    # (incus.nixlab.qenta.fr:8443), restreint aux sources LAN/VPN
    # d'administration — voir hosts/homelab-01/configuration.nix.
    ui.enable = true;

    preseed = {
      config = {
        # Le démon Incus n'écoute que sur le loopback : aucun accès direct
        # depuis le LAN. L'accès externe passe par Caddy
        # (incus.nixlab.qenta.fr:8443), limité aux sources LAN/VPN
        # d'administration (403 sinon), qui relaie vers ce port en HTTPS avec
        # vérification TLS désactivée côté backend (certificat auto-signé
        # d'Incus). Voir configuration.nix.
        "core.https_address" = "127.0.0.1:${toString cfg.incusUiPort}";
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
          driver = "btrfs";
          config = {
            size = cfg.image.poolSize;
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
              # Le pool Btrfs est limité à 8 Gio ; conserver de la marge pour
              # le volume persistant et les snapshots.
              size = "6GiB";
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
