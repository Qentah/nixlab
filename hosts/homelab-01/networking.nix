# Réseau de l'hôte homelab-01 : IP statique 10.64.1.202/16 sur ens18,
# passerelle 10.64.1.254. Le bridge « incusbr0 » (10.20.10.0/24) est créé
# et géré par Incus (voir incus.nix) — il ne doit pas être touché par
# NetworkManager.
{ ... }:

{
  networking.networkmanager.enable = true;

  # IP statique sur ens18 (hors plage DHCP dnsmasq 10.64.1.100-200).
  networking.interfaces.ens18 = {
    useDHCP = false;
    ipv4.addresses = [{
      address = "10.64.1.202";
      prefixLength = 16;
    }];
  };
  networking.defaultGateway = "10.64.1.254";
  networking.nameservers = [ "10.64.1.254" ];
}
