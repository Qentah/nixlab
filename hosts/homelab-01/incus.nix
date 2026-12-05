# Service Incus de l'hôte : démon, utilisateur admin, et preseed idempotent
# qui crée le bridge « incusbr0 » (10.20.10.1/24, NAT), le pool de stockage
# « default » et le profil par défaut (nic sur incusbr0 + disque 35 GiB).
{ config, lib, pkgs, modulesPath, ... }:

{
  imports = [
    "${modulesPath}/virtualisation/incus.nix"
  ];

  virtualisation.incus = {
    enable = true;
    ui.enable = false;

    preseed = {
      networks = [
        {
          name = "incusbr0";
          type = "bridge";
          config = {
            "ipv4.address" = "10.20.10.1/24";
            "ipv4.nat" = "true";
          };
        }
      ];

      storage_pools = [
        {
          name = "default";
          driver = "dir";
          config = {
            source = "/var/lib/incus/storage-pools/default";
          };
        }
      ];

      profiles = [
        {
          name = "default";
          devices = {
            eth0 = {
              name = "eth0";
              network = "incusbr0";
              type = "nic";
            };
            root = {
              path = "/";
              pool = "default";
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
