# Options partagées du lab NixLab (namespace nixlab.*).
# Centralise adresses, noms d'instances et paramètres d'exposition/secrets.
{ config, lib, ... }:

let
  cfg = config.nixlab;
in
{
  options.nixlab = {
    # Nom de domaine public servant Vaultwarden (certificat Let's Encrypt via
    # Caddy, challenge DNS-01 Infomaniak). Source de vérité unique pour le
    # domaine ; utilisé pour dériver nixlab.publicUrl.
    domain = lib.mkOption {
      type = lib.types.str;
      default = "vault.qenta.fr";
      example = "vault.qenta.fr";
      description = ''
        Nom de domaine public servant Vaultwarden derrière Caddy. Le certificat
        est obtenu par challenge DNS-01 (Infomaniak). L'IP LAN conserve un
        certificat auto-signé (tls internal).
      '';
    };

    # Point d'entrée public derrière Caddy (URL annoncée à Vaultwarden et
    # vérifiée par scripts/deploy.sh verify). Pas de défaut ici : la valeur
    # dérivée (https://<nixlab.domain>) est posée via lib.mkDefault dans le
    # bloc config ci-dessous — surchargeable par n'importe quelle
    # configuration hôte/conteneur.
    publicUrl = lib.mkOption {
      type = lib.types.str;
      example = "https://vault.qenta.fr";
      description = ''
        URL publique utilisée par le proxy Caddy derrière lequel Vaultwarden
        est exposé. Lue par DOMAIN de Vaultwarden et les tests de bout en bout.
      '';
    };

    network = {
      bridge = lib.mkOption {
        type = lib.types.str;
        default = "incusbr0";
        description = "Nom du pont Incus créé sur l'hôte.";
      };
      subnet = lib.mkOption {
        type = lib.types.str;
        default = "10.20.10.0/24";
        description = "Sous-réseau IPv4 du pont Incus.";
      };
      prefixLength = lib.mkOption {
        type = lib.types.int;
        default = 24;
        description = "Préfixe CIDR appliqué aux interfaces des conteneurs.";
      };
      gateway = lib.mkOption {
        type = lib.types.str;
        default = "10.20.10.1";
        description = "Passerelle IPv4 (hôte sur le pont) utilisée en config statique des conteneurs.";
      };
      vaultIp = lib.mkOption {
        type = lib.types.str;
        default = "10.20.10.20";
        description = "Adresse IPv4 fixe de l'instance vault-01.";
      };
      dnsServers = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "10.64.1.254" ];
        description = "Serveurs DNS appliqués dans les conteneurs (statique).";
      };
      hostLanIp = lib.mkOption {
        type = lib.types.str;
        default = "10.64.1.202";
        description = "Adresse LAN de l'hôte (DOMAIN Vaultwarden, tests).";
      };
    };

    instances = {
      vault = lib.mkOption {
        type = lib.types.str;
        default = "vault-01";
        description = "Nom de l'instance Incus Vaultwarden.";
      };
    };

    image = {
      alias = lib.mkOption {
        type = lib.types.str;
        default = "nixlab-nixos";
        description = "Alias de l'image de base Incus importée sur l'hôte.";
      };
      volume = lib.mkOption {
        type = lib.types.str;
        default = "nixlab-vaultwarden";
        description = "Nom du volume Incus servant /var/lib/vaultwarden.";
      };
      pool = lib.mkOption {
        type = lib.types.str;
        default = "default";
        description = "Nom du pool de stockage Incus utilisé.";
      };
    };

    # Port d'écoute HTTP de Vaultwarden dans vault-01 (ROCKET_PORT).
    vaultwardenPort = lib.mkOption {
      type = lib.types.int;
      default = 8222;
      description = "Port HTTP de Vaultwarden dans vault-01 (ROCKET_PORT).";
    };

    # Port TCP d'écoute de l'interface web Incus (core.https_address du démon
    # sur l'hôte ; ouvert dans le pare-feu hôte).
    incusUiPort = lib.mkOption {
      type = lib.types.port;
      default = 8443;
      description = "Port d'écoute de l'interface web/démon Incus sur l'hôte.";
    };

    # Utilisateur administrateur présent dans l'image et les instances.
    adminUser = lib.mkOption {
      type = lib.types.str;
      default = "admin";
      description = "Utilisateur Linux administrateur (SSH par clé, sudo).";
    };
  };

  config = {
    # Valeur par défaut dérivée du domaine public (Let's Encrypt).
    # mkDefault → surchargeable par toute autre définition de nixlab.publicUrl.
    nixlab.publicUrl = lib.mkDefault "https://${cfg.domain}";

    assertions = [
      {
        assertion = lib.hasInfix "." cfg.network.subnet;
        message = "nixlab.network.subnet doit être un CIDR valide (ex. 10.20.10.0/24).";
      }
    ];
  };
}