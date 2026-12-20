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
      assistant = lib.mkOption {
        type = lib.types.str;
        default = "assistant-01";
        description = "Nom de l'instance Incus de l'assistant IA (DSH + Telegram).";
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
        default = "64GiB";
        description = "Taille du pool Btrfs Incus adossé à un fichier sur le système de fichiers hôte.";
      };
    };

    # Port d'écoute HTTP de Vaultwarden dans vault-01 (ROCKET_PORT).
    vaultwardenPort = lib.mkOption {
      type = lib.types.int;
      default = 8222;
      description = "Port HTTP de Vaultwarden dans vault-01 (ROCKET_PORT).";
    };

    # Port TCP d'écoute du démon Incus (core.https_address) : uniquement sur le
    # loopback de l'hôte (127.0.0.1), utilisé comme backend par Caddy.
    incusUiPort = lib.mkOption {
      type = lib.types.port;
      default = 8443;
      description = "Port d'écoute loopback du démon Incus (backend Caddy).";
    };

    # Ports publics des services derrière Caddy. Le port 8222 reste interne
    # à Vaultwarden et n'est jamais ouvert sur l'hôte. incusPublicPort est le
    # port d'écoute de Caddy sur hostLanIp (ouvert au pare-feu) : le site Incus
    # n'autorise que les sources LAN/VPN (private_ranges + 100.64.0.0/10) et
    # répond 403 sinon ; le démon, lui, n'écoute que sur le loopback.
    vaultPublicPort = lib.mkOption {
      type = lib.types.port;
      default = 443;
      description = "Port HTTPS public de Vaultwarden derrière Caddy.";
    };
    incusPublicPort = lib.mkOption {
      type = lib.types.port;
      default = 8443;
      description = "Port HTTPS public de l'interface Incus derrière Caddy (Caddy sur hostLanIp ; LAN/VPN seulement, 403 sinon).";
    };

    # Utilisateur administrateur présent dans l'image et les instances.
    adminUser = lib.mkOption {
      type = lib.types.str;
      default = "admin";
      description = "Utilisateur Linux administrateur (SSH par clé, sudo).";
    };

    # Sauvegardes de Vaultwarden : snapshots froids horaires locaux (Btrfs COW)
    # et exports complets quotidiens chiffrés vers les cibles distantes déclarées
    # hors dépôt dans /etc/nixlab/backup.conf (fichier unique : blocs INI [nom]
    # = remote rclone + path + day facultatif (1 par défaut) ; cibles kDrive
    # Infomaniak : fichier stable versionné par le serveur, sans purge.
    # Voir hosts/homelab-01/backup.nix et scripts/backup.sh.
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
          Préfixe des archives complètes quotidiennes exportées vers les cibles
          actives déclarées dans /etc/nixlab/backup.conf.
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
          quotidien et les contrôles bloquants de `deploy.sh verify` et
          `nixlab-health` (défaut : 2 h).
        '';
      };
      maxArchiveAgeSeconds = lib.mkOption {
        type = lib.types.int;
        default = 93600;
        description = ''
          Âge maximal toléré (secondes) de la dernière archive complète sur
          chaque cible hors site pour `deploy.sh verify` et `nixlab-health`
          (défaut : 26 h).
        '';
      };
    };

    # Contrôles de santé : `deploy.sh verify` (au déploiement) et le paquet
    # `nixlab-health` (minuterie périodique légère + contrôle approfondi
    # hebdomadaire). Les seuils sont des pourcentages d'occupation des systèmes
    # de fichiers ; un dépassement du seuil critique est bloquant, un
    # dépassement du seuil d'avertissement est signalé.
    health = {
      schedule = lib.mkOption {
        type = lib.types.str;
        default = "*:3/15";
        description = ''
          Expression OnCalendar systemd du contrôle de santé léger
          (défaut : toutes les 15 minutes à :03, :18, :33 et :48). Le décalage
          à la minute 3 évite la fenêtre froide du snapshot horaire, déclenché
          à :00 avec AccuracySec=1min et qui arrête brièvement Vaultwarden
          (sinon une sonde de santé concurrente reçoit un 502 transitoire).
        '';
      };
      deepSchedule = lib.mkOption {
        type = lib.types.str;
        default = "Sun *-*-* 03:37:00";
        description = ''
          Expression OnCalendar systemd du contrôle approfondi hebdomadaire
          (drill d'intégrité du dernier snapshot + présence des archives
          distantes ; défaut : dimanche à 03:37, heure locale de l'hôte,
          après l'export quotidien de 02:15 et hors des ticks légers ; les
          exécutions simultanées sont de toute façon sérialisées par flock).
        '';
      };
      lightMaxAgeSeconds = lib.mkOption {
        type = lib.types.int;
        default = 2700;
        description = ''
          Âge maximal toléré (secondes) depuis le dernier déclenchement du
          contrôle léger (défaut : 45 min, soit trois ticks de 15 min). Au-delà,
          la surveillance des tâches planifiées signale que la minuterie ne
          s'exécute plus comme prévu. À augmenter si `schedule` est ralenti.
        '';
      };
      deepMaxAgeSeconds = lib.mkOption {
        type = lib.types.int;
        default = 648000;
        description = ''
          Âge maximal toléré (secondes) depuis le dernier contrôle approfondi
          réussi ou son dernier déclenchement (défaut : 7,5 jours pour une
          planification hebdomadaire). Au-delà, la surveillance ou le contrôle
          léger signale l'absence de la tâche. À augmenter si `deepSchedule`
          est ralenti.
        '';
      };
      watchdogMaxAgeSeconds = lib.mkOption {
        type = lib.types.int;
        default = 1200;
        description = ''
          Âge maximal toléré (secondes) depuis le dernier déclenchement de la
          minuterie de surveillance des tâches planifiées (défaut : 20 min
          pour un passage toutes les 5 min).
        '';
      };
      diskWarnPercent = lib.mkOption {
        type = lib.types.int;
        default = 80;
        description = ''
          Seuil d'avertissement d'occupation (%) du système de fichiers hôte
          et du pool de stockage Incus.
        '';
      };
      diskCriticalPercent = lib.mkOption {
        type = lib.types.int;
        default = 90;
        description = ''
          Seuil critique d'occupation (%) du système de fichiers hôte et du
          pool de stockage Incus : bloquant pour `verify` et `nixlab-health`.
        '';
      };
      tlsWarnDays = lib.mkOption {
        type = lib.types.int;
        default = 14;
        description = ''
          Nombre de jours restants avant expiration d'un certificat TLS public
          à partir duquel un avertissement est émis (Caddy renouvelle via ACME
          DNS-01 Infomaniak).
        '';
      };
    };

    # Journal d'événements partagé (hôte + futurs consommateurs) : les faits
    # (échecs systemd, signaux de santé, watchdog) sont publiés dans un dossier
    # puis relayés vers Telegram.
    events = {
      dir = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/nixlab-events";
        description = ''
          Dossier du journal d'événements NixLab (inbox/, archive/,
          dead-letter/), partagé entre producteurs, relais et futurs
          consommateurs (montage lecture seule dans un conteneur Incus).
        '';
      };
      archiveDays = lib.mkOption {
        type = lib.types.int;
        default = 30;
        description = ''
          Rétention (jours) des événements archivés par le relais ; les faits
          plus anciens sont purgés automatiquement.
        '';
      };
    };

    # Notifications Telegram des événements (hôte uniquement). Un même échec
    # persistant n'est pas répété à chaque tick : cooldown par unité source,
    # état persistant du relais dans /var/lib/nixlab-event-relay.
    notify = {
      cooldownSeconds = lib.mkOption {
        type = lib.types.int;
        default = 21600;
        description = ''
          Délai minimal (secondes) entre deux alertes Telegram pour une même
          unité en échec (défaut : 6 h). Un envoi en erreur n'est pas compté
          comme envoyé et sera retenté au prochain échec.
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
        assertion = builtins.match "([0-9]{1,3}\\.){3}[0-9]{1,3}" cfg.network.hostLanIp != null;
        message = "nixlab.network.hostLanIp doit être une adresse IPv4 non vide (NIXLAB_SSH_HOST depuis .ssh/connections.conf à l'évaluation impure).";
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
        assertion = cfg.backup.maxSnapshotAgeSeconds >= 1 && cfg.backup.maxArchiveAgeSeconds >= 1;
        message = "nixlab.backup.maxSnapshotAgeSeconds et maxArchiveAgeSeconds doivent être des entiers positifs.";
      }
      {
        assertion = cfg.health.diskWarnPercent >= 1 && cfg.health.diskWarnPercent <= 100
          && cfg.health.diskCriticalPercent >= 1 && cfg.health.diskCriticalPercent <= 100
          && cfg.health.diskWarnPercent < cfg.health.diskCriticalPercent;
        message = "nixlab.health.diskWarnPercent et diskCriticalPercent doivent être des pourcentages (1..100) avec diskWarnPercent < diskCriticalPercent.";
      }
      {
        assertion = cfg.health.tlsWarnDays >= 1;
        message = "nixlab.health.tlsWarnDays doit être un entier positif.";
      }
      {
        assertion = cfg.health.lightMaxAgeSeconds >= 1 && cfg.health.deepMaxAgeSeconds >= 1
          && cfg.health.watchdogMaxAgeSeconds >= 1;
        message = "nixlab.health.lightMaxAgeSeconds, deepMaxAgeSeconds et watchdogMaxAgeSeconds doivent être des entiers positifs.";
      }
      {
        assertion = cfg.notify.cooldownSeconds >= 0;
        message = "nixlab.notify.cooldownSeconds doit être un entier positif ou nul.";
      }
      {
        assertion = lib.hasPrefix "/" cfg.events.dir && cfg.events.archiveDays >= 1;
        message = "nixlab.events.dir doit être un chemin absolu et archiveDays un entier positif.";
      }
    ];
  };
}
