# Options partagées du lab NixLab (namespace nixlab.*).
# Centralise adresses, noms d'instances et paramètres d'exposition/secrets.
{ config, lib, ... }:

let
  cfg = config.nixlab;
in
{
  options.nixlab = {
    # Domaine public derrière Caddy. Vide = Caddy écoute en HTTP simple sur :80
    # (mode lab, pas de TLS). Renseigner un domaine + DNS pour activer le HTTPS
    # automatique de Caddy (ACME).
    domain = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "lab.example.com";
      description = ''
        Domaine public utilisé par Caddy comme reverse proxy. Si vide, Caddy
        sert en HTTP simple (mode lab). À saisir pour activer TLS automatique.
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
      caddyIp = lib.mkOption {
        type = lib.types.str;
        default = "10.20.10.10";
        description = "Adresse IPv4 fixe de l'instance caddy-01.";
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
        default = "10.64.1.191";
        description = "Adresse LAN de l'hôte (DOMAIN Vaultwarden, tests).";
      };
    };

    instances = {
      caddy = lib.mkOption {
        type = lib.types.str;
        default = "caddy-01";
        description = "Nom de l'instance Incus du reverse proxy Caddy.";
      };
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
        assertion = builtins.substring 0 1 cfg.network.caddyIp != "0";
        message = "nixlab.network.caddyIp semble invalide.";
      }
    ];
  };
}