# Options partagées du lab NixLab (namespace nixlab.*).
# Centralise adresses, noms d'instances et paramètres d'exposition/secrets.
{ config, lib, ... }:

let
  cfg = config.nixlab;
in
{
  options.nixlab = {
    # Domaine de base du lab. Source de vérité unique pour les sous-domaines
    # (vault.<domain>, incus.<domain>, …) et les certificats wildcard.
    domain = lib.mkOption {
      type = lib.types.str;
      default = "lab.qenta.fr";
      example = "lab.qenta.fr";
      description = ''
        Domaine de base du lab (sans sous-domaine). Les services sont exposés
        sous des sous-domaines dérivés : vault.<domain>, incus.<domain>, etc.
        Le certificat est obtenu en wildcard (*.<domain>) par challenge DNS-01
        (Infomaniak). L'IP LAN conserve un certificat auto-signé (tls internal).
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

    # Sauvegardes Vaultwarden : hot (horaire, incrémental, Freebox SMB)
    # et cold (quotidien, archive chiffrée, kDrive Infomaniak via WebDAV).
    backup = {
      freeboxRemote = lib.mkOption {
        type = lib.types.str;
        default = "freebox";
        description = "Nom du remote rclone Freebox (SMB3).";
      };
      freeboxPath = lib.mkOption {
        type = lib.types.str;
        default = "Files/vaultwarden/hot";
        description = "Chemin de base sur le share Freebox (répertoires datés).";
      };
      freeboxRetentionDays = lib.mkOption {
        type = lib.types.int;
        default = 7;
        description = "Rétention (jours) des snapshots hot sur la Freebox.";
      };
      kdriveRemote = lib.mkOption {
        type = lib.types.str;
        default = "kdrive";
        description = "Nom du remote rclone kDrive (via WebDAV).";
      };
      kdrivePath = lib.mkOption {
        type = lib.types.str;
        default = "Mon dossier/Backup/Vault";
        description = "Chemin sur kDrive (archives cold chiffrées).";
      };
      kdriveRetentionHours = lib.mkOption {
        type = lib.types.int;
        default = 72;
        description = "Rétention (heures) des archives cold sur kDrive.";
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = lib.hasInfix "." cfg.network.subnet;
        message = "nixlab.network.subnet doit être un CIDR valide (ex. 10.20.10.0/24).";
      }
    ];
  };
}