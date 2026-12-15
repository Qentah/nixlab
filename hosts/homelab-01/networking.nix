# Réseau de l'hôte homelab-01 : NetworkManager reçoit l'adresse, la passerelle
# et le DNS par DHCP. NIXLAB_SSH_HOST doit correspondre à une réservation DHCP
# pour que Caddy puisse écouter sur l'adresse attendue. Le bridge Incus reste indépendant.
{ ... }:

{
  networking.networkmanager.enable = true;
}
