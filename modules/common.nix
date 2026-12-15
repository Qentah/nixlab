# Options partagées du lab NixLab (namespace nixlab.*).
# Centralise adresses, noms d'instances et paramètres d'exposition/secrets.
{ config, lib, ... }:

let
  cfg = config.nixlab;
in
{
  options.nixlab = {
    # Domaine de base du lab, sans schéma ni sous-domaine de service.
    # Les services ajoutent leur sous-domaine et leur port public.
    baseDomain = lib.mkOption {
      type = lib.types.str;
      default = "nixlab.qenta.fr";
      example = "nixlab.qenta.fr";
      description = ''
        Domaine de base du lab, sans schéma. Aucun service n'écoute à la racine ;
        les services utilisent des sous-domaines et ports dédiés (par exemple
        https://vault.nixlab.qenta.fr:443 et https://incus.nixlab.qenta.fr:8443).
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
        description = "Serveurs DNS des conteneurs (statique) ; distincts du DNS hôte reçu par DHCP.";
      };
      hostLanIp = lib.mkOption {
        type = lib.types.str;
        default = builtins.getEnv "NIXLAB_SSH_HOST";
        description = "Adresse de connexion de l'hôte, fournie depuis .ssh/connections.conf à l'évaluation impure.";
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
        default = "nixlab-btrfs";
        description = "Nom du pool de stockage Btrfs Incus utilisé.";
      };
      poolSize = lib.mkOption {
        type = lib.types.str;
        default = "8GiB";
        description = "Taille du pool Btrfs Incus adossé à un fichier sur le système de fichiers hôte.";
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

    # Ports publics des services derrière Caddy. Le port 8222 reste interne
    # à Vaultwarden et n'est jamais ouvert sur l'hôte.
    vaultPublicPort = lib.mkOption {
      type = lib.types.port;
      default = 443;
      description = "Port HTTPS public de Vaultwarden derrière Caddy.";
    };
    incusPublicPort = lib.mkOption {
      type = lib.types.port;
      default = 8443;
      description = "Port HTTPS public de l'interface Incus derrière Caddy.";
    };

    # Utilisateur administrateur présent dans l'image et les instances.
    adminUser = lib.mkOption {
      type = lib.types.str;
      default = "admin";
      description = "Utilisateur Linux administrateur (SSH par clé, sudo).";
    };

  };

  config = {
    assertions = [
      {
        assertion = lib.hasInfix "." cfg.network.subnet;
        message = "nixlab.network.subnet doit être un CIDR valide (ex. 10.20.10.0/24).";
      }
      {
        assertion = builtins.match "[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*" cfg.baseDomain != null;
        message = "nixlab.baseDomain doit être un nom de domaine sans schéma ni sous-domaine de service (ex. nixlab.qenta.fr).";
      }
    ];
  };
}