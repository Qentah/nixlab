# Tailscale optionnel : client simple, sans subnet router ni exit node.
#
# Le démon et l'unité d'autoconnexion nixpkgs sont toujours installés, mais la
# connexion n'est tentée que si la clé d'authentification est présente dans
# /etc/nixlab/tailscale.authkey. La clé est un secret hors dépôt, installé en
# 0600 par scripts/deploy.sh (étapes host ou tailscale) depuis
# ~/.config/nixlab/tailscale.authkey ; elle n'est jamais copiée dans le store
# Nix et n'est lue par tailscaled-autoconnect.service qu'au moment de
# l'enregistrement de l'hôte.
{ ... }:

let
  # Chaîne volontaire (pas un chemin littéral Nix) : la clé reste hors du store
  # et est lue au runtime par le service amont. Le script généré fait
  # « cat /etc/nixlab/tailscale.authkey ».
  authKeyFile = "/etc/nixlab/tailscale.authkey";
in
{
  services.tailscale = {
    enable = true;
    inherit authKeyFile;
    # Pas de routage Tailscale : l'hôte reste accessible par son adresse 100.x
    # (Caddy @admin inclut déjà 100.64.0.0/10) sans modifier le routage,
    # le pare-feu (UDP 41641 non ouvert) ni checkReversePath = true.
    # « client » passerait le reverse path filtering à "loose" : ne pas le faire.
    useRoutingFeatures = "none";
    # Ne pas laisser Tailscale réécrire le DNS de l'hôte (NetworkManager/DHCP
    # et dnsmasq du bridge continuent de fonctionner) ; les clients du tailnet
    # résolvent le nom MagicDNS de leur côté.
    # Nom de l'appareil et de son entrée MagicDNS : « nixlab ». --hostname est
    # appliqué au moment de l'enregistrement ; extraSetFlags le réapplique à
    # chaud via tailscaled-set.service pour un appareil déjà Running.
    # L'adresse IPv4 souhaitée (100.64.2.254) n'est pas réglable ici :
    # Tailscale attribue les adresses et seul un administrateur du tailnet peut
    # la changer dans la console (IP pool, beta). Voir deploy.sh/verify, qui
    # avertit si l'adresse actuelle diffère.
    # Tailscale SSH (:22 sur l'adresse Tailscale, authentification par identité
    # du tailnet) : « --ssh » est appliqué à l'enregistrement et réappliqué à
    # chaud. L'OpenSSH classique reste en place pour le LAN ; les connexions
    # SSH entrantes depuis le tailnet vers l'IP Tailscale sont interceptées par
    # Tailscale. L'autorisation vient de la politique ACL du tailnet (règle
    # « ssh » ; users: ["admin"] pour limiter à admin), pas d'authorized_keys.
    extraUpFlags = [ "--accept-dns=false" "--hostname=nixlab" "--ssh" ];
    extraSetFlags = [ "--hostname=nixlab" "--ssh" ];
  };

  # Le module nixpkgs active tailscaled-autoconnect dès que authKeyFile est non
  # nul ; sans clé, le service attendrait puis échouerait. ConditionPathExists
  # le neutralise tant que la clé n'est pas installée (unité « skipped » au
  # boot). deploy.sh tailscale la démarre explicitement après installation de
  # la clé, et deploy.sh host le fait après le switch si la clé est présente.
  systemd.services.tailscaled-autoconnect.unitConfig.ConditionPathExists = authKeyFile;

  # Même condition pour le service qui réapplique les réglages (dont le nom
  # d'hôte) : sans clé, Tailscale reste inactif et aucune unité n'échoue.
  systemd.services.tailscaled-set.unitConfig.ConditionPathExists = authKeyFile;
}
