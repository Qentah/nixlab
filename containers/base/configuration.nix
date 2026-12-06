# Conteneur de référence du lab : socle minimal (pas de service applicatif)
# utilisé comme modèle pour construire l image d import Incus (alias défini
# par nixlab.image.alias). Le réseau reste en DHCP.
{ ... }:

{
  networking.useDHCP = true;
}
