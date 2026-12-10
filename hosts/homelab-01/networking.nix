# Réseau de l'hôte homelab-01 : le LAN reste géré par NetworkManager
# (ens18 en DHCP, adresse actuelle 10.64.1.191/16, passerelle 10.64.1.254).
# Le bridge « incusbr0 » (10.20.10.0/24) est créé et géré par Incus
# (voir incus.nix) — il ne doit pas être touché par NetworkManager.
{ ... }:

{
  networking.networkmanager.enable = true;
  networking.interfaces.ens18.useDHCP = true;
}
