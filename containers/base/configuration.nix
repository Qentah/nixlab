# Conteneur de référence du lab : socle minimal (pas de service applicatif)
# utilisé comme modèle pour construire l image d import Incus (alias défini
# par nixlab.image.alias). Le réseau reste en DHCP quel que soit l endroit où
# l instance est finalement démarrée ; seules caddy-01 et vault-01 ont une IP fixe.
{ ... }:

{
  nixlab.domain = "base.lab.localhost";

  networking.useDHCP = true;
}
