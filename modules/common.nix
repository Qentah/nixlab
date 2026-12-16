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

    # Sauvegardes de Vaultwarden : snapshots froids horaires locaux (Btrfs COW)
    # et exports complets quotidiens chiffrés vers le stockage LAN et le WebDAV
    # distant. Voir hosts/homelab-01/backup.nix et scripts/backup.sh.
    backup = {
      snapshotPrefix = lib.mkOption {
        type = lib.types.str;
        default = "nixlab-hourly";
        description = ''
          Préfixe des snapshots froids horaires locaux du volume Vaultwarden.
          Les noms sont horodatés en UTC (ex. nixlab-hourly-20261216T011500Z).
        '';
      };
      localKeep = lib.mkOption {
        type = lib.types.int;
        default = 168;
        description = ''
          Nombre de snapshots froids horaires conservés localement dans le pool
          Btrfs : 24 × 7 = 168, soit 7 jours.
        '';
      };
      fullPrefix = lib.mkOption {
        type = lib.types.str;
        default = "nixlab-vaultwarden-full";
        description = ''
          Préfixe des archives complètes quotidiennes exportées hors site
          (stockage LAN et WebDAV distant).
        '';
      };
      lanKeep = lib.mkOption {
        type = lib.types.int;
        default = 7;
        description = ''
          Nombre d'archives complètes quotidiennes conservées sur le stockage
          LAN (SMB3/FTP via rclone) : les 7 derniers jours en full.
        '';
      };
      webdavKeep = lib.mkOption {
        type = lib.types.int;
        default = 2;
        description = ''
          Nombre d'archives complètes quotidiennes conservées sur le WebDAV
          distant : les 2 derniers jours.
        '';
      };
      dailySchedule = lib.mkOption {
        type = lib.types.str;
        default = "*-*-* 02:15:00";
        description = ''
          Expression OnCalendar systemd de l'export complet quotidien
          (heure locale de l'hôte, Europe/Paris).
        '';
      };
      maxSnapshotAgeSeconds = lib.mkOption {
        type = lib.types.int;
        default = 7200;
        description = ''
          Âge maximal toléré (secondes) du dernier snapshot pour l'export
          quotidien et le contrôle bloquant de `deploy.sh verify` (défaut : 2 h).
        '';
      };
      maxArchiveAgeSeconds = lib.mkOption {
        type = lib.types.int;
        default = 93600;
        description = ''
          Âge maximal toléré (secondes) de la dernière archive complète sur
          chaque cible hors site pour `deploy.sh verify` (défaut : 26 h).
        '';
      };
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
      {
        assertion = cfg.backup.localKeep >= 1;
        message = "nixlab.backup.localKeep doit être un entier positif (nombre de snapshots horaires conservés).";
      }
      {
        assertion = cfg.backup.lanKeep >= 1;
        message = "nixlab.backup.lanKeep doit être un entier positif (archives full conservées sur le LAN).";
      }
      {
        assertion = cfg.backup.webdavKeep >= 1;
        message = "nixlab.backup.webdavKeep doit être un entier positif (archives full conservées sur le WebDAV).";
      }
      {
        assertion = cfg.backup.maxSnapshotAgeSeconds >= 1 && cfg.backup.maxArchiveAgeSeconds >= 1;
        message = "nixlab.backup.maxSnapshotAgeSeconds et maxArchiveAgeSeconds doivent être des entiers positifs.";
      }
    ];
  };
}