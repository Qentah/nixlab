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
    # Serve the Incus web UI on the daemon's HTTPS listener and bind it on a
    # TCP port so it is reachable over the network at https://10.64.1.191:8443
    # (the daemon otherwise listens only on its local UNIX socket). The port is
    # opened in the host firewall in configuration.nix. NOTE: this also exposes
    # the Incus REST API on those interfaces -- keep it off untrusted networks.
    ui.enable = true;

    preseed = {
      # Expose the Incus daemon (and web UI) on a TCP port so it is reachable
      # from the LAN at https://10.64.1.191:8443 (the daemon otherwise listens
      # only on its local UNIX socket). The port is opened in the host firewall
      # in configuration.nix. NOTE: this also exposes the Incus REST API on those
      # interfaces -- keep it off untrusted networks.
      config = {
        "core.https_address" = "0.0.0.0:8443";
      };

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
