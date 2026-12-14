# Configuration de l'hôte NixOS du lab « homelab-01 ».
# Déploiement : scripts/deploy.sh host (depuis /home/admin/nixlab sur l'hôte).
{ config, lib, pkgs, modulesPath, ... }:

let
  cfg = config.nixlab;
in
{
  imports = [
    ./hardware-configuration.nix
    ./networking.nix
    ./incus.nix
  ];

  boot.loader.grub = {
    enable = true;
    device = "/dev/sda";
    useOSProber = true;
  };

  networking.hostName = "homelab-01";

  time.timeZone = "Europe/Paris";

  i18n.defaultLocale = "fr_FR.UTF-8";
  i18n.extraLocaleSettings = {
    LC_ADDRESS = "fr_FR.UTF-8";
    LC_IDENTIFICATION = "fr_FR.UTF-8";
    LC_MEASUREMENT = "fr_FR.UTF-8";
    LC_MONETARY = "fr_FR.UTF-8";
    LC_NAME = "fr_FR.UTF-8";
    LC_NUMERIC = "fr_FR.UTF-8";
    LC_PAPER = "fr_FR.UTF-8";
    LC_TELEPHONE = "fr_FR.UTF-8";
    LC_TIME = "fr_FR.UTF-8";
  };

  console.keyMap = "fr";
  services.xserver.xkb.layout = "fr";

  users.users.${cfg.adminUser} = {
    isNormalUser = true;
    description = "Administrateur du lab";
    extraGroups = [ "networkmanager" "wheel" "incus-admin" ];
    # Mot de passe défini manuellement sur l'hôte existant (« passwd admin »).
    # Pour une installation neuve, le définir ici avant le premier switch.
  };

  nix.settings = {
    experimental-features = [ "nix-command" "flakes" ];
  };

  nixpkgs.config.allowUnfree = true;

  services.openssh = {
    enable = true;
    settings.PasswordAuthentication = lib.mkDefault true;
  };

  environment.systemPackages = with pkgs; [
    git
    age
    sops
    jq
    rclone
    sqlite
  ];

  # Le pare-feu n'accepte SSH/HTTP/HTTPS que depuis le LAN ; le bridge Incus
  # est déclaré de confiance pour que les conteneurs joignent l'hôte et Internet.
  # Le port UI Incus (nixlab.incusUiPort) n'est PLUS ouvert : l'UI/API Incus
  # n'écoute que sur le loopback (hosts/homelab-01/incus.nix) et est exposée
  # au LAN/Internet uniquement via Caddy (incus.<domain>).
  networking.nftables.enable = true;
  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ 22 80 443 ];
    trustedInterfaces = [ cfg.network.bridge ];
    # Désactive le filtrage de chemin inverse strict pour permettre le trafic
    # provenant de sous-réseaux routés (ex. Tailscale subnet router) dont la
    # source (100.x.x.x) n'est pas directement joignable via ens18.
    checkReversePath = false;
  };

  # Caddy reverse proxy sur l'hôte : sert Vaultwarden en HTTPS (port 443)
  # avec un certificat auto-signé (tls internal) pour satisfaire l'API
  # Subtle Crypto du navigateur. Le port 80 redirige vers HTTPS.
  services.caddy = {
    enable = true;
    # Utilisateur « caddy » dédié (défaut du module) : StateDirectory
    # /var/lib/caddy + ProtectHome gérés par systemd. En « root », le
    # $HOME du système est en lecture seule → Caddy échouait à écrire
    # certificats et locks (mkdir /root/.local: read-only file system).

    # Hôte headless sans certutil/NSS ni JAVA_HOME : Caddy échouait à
    # installer sa racine CA locale dans les magasins de confiance
    # système (« failed to install root certificate … tee: exit status 1 »
    # à chaque démarrage). On saute cette installation ; la racine reste
    # dans le stockage Caddy (pki/authorities/local/root.crt), importable
    # à la main dans les clients si besoin.

    # Un site « :443 » sans hôte n'active PAS le HTTPS automatique de
    # Caddy (docs : « Not providing any hostnames or IP addresses in the
    # config ») → aucun certificat n'est émis → le handshake échouait en
    # « tlsv1 alert internal error » (en silence : logFormat = ERROR).
    # Le site porte donc l'IP du hôte (nixlab.network.hostLanIp) : les IP
    # sont servies via la CA interne (tls internal). Le bloc http:// porte
    # le même hôte : ses routes (avec hôte) priment sur la redirection
    # automatique, insérée après → redir 301 explicite et déterministe.
    # Caddy reconstruit avec le plugin DNS Infomaniak pour le challenge DNS-01.
    # Le hash est dérivé au premier build (nix affiche le hash attendu en cas
    # de mismatch) ; lib.fakeHash déclenche ce calcul.
    package = pkgs.caddy.withPlugins {
      plugins = [ "github.com/caddy-dns/infomaniak@v1.0.2" ];
      hash = "sha256-pJhEyf+XE/xvYp6+7X8Cop6rFz29NzKv3aaaaW+jp3U=";
    };

    # Token Infomaniak fourni hors du store Nix via fichier non suivi.
    environmentFile = "/etc/nixlab/caddy.env";

    globalConfig = "skip_install_trust";
    extraConfig = ''
      http://${cfg.network.hostLanIp} {
        redir https://vault.${cfg.domain}{uri} permanent
      }
      ${cfg.network.hostLanIp} {
        tls internal
        reverse_proxy ${cfg.network.vaultIp}:${toString cfg.vaultwardenPort}
      }
      *.${cfg.domain} {
        tls {
          dns infomaniak {$INFOMANIAK_API_TOKEN}
        }
        @vault host vault.${cfg.domain}
        handle @vault {
          reverse_proxy ${cfg.network.vaultIp}:${toString cfg.vaultwardenPort}
        }
        @incus host incus.${cfg.domain}
        handle @incus {
          reverse_proxy https://127.0.0.1:${toString cfg.incusUiPort} {
            transport http {
              tls_insecure_skip_verify
            }
          }
        }
      }
    '';
  };

  # Sortie Internet des conteneurs : masquerade natif géré par Incus
  # (ipv4.nat=true sur incusbr0, préseed de hosts/homelab-01/incus.nix).
  # Caddy tourne maintenant sur l'hôte (pas de DNAT nécessaire).
  networking.nat = {
    enable = true;
    externalInterface = "ens18";
  };

  # --- Sauvegardes Vaultwarden ---
  # Hot (horaire) : snapshot SQLite sans arrêt + push Freebox SMB.
  systemd.services.nixlab-backup-hot = {
    description = "Sauvegarde hot Vaultwarden + push Freebox (horaire)";
    path = [ pkgs.bash pkgs.nix pkgs.rclone pkgs.sqlite pkgs.incus pkgs.coreutils pkgs.findutils pkgs.gnutar ];
    serviceConfig = {
      Type = "oneshot";
      Environment = "HOME=/home/admin";
      TimeoutStartSec = "30min";
      ExecStart = "/home/admin/nixlab/scripts/backup-hot.sh";
    };
  };
  systemd.timers.nixlab-backup-hot = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      Persistent = true;
      RandomizedDelaySec = "5m";
    };
  };

  # Cold (quotidien 03:00) : archive chiffrée + push kDrive.
  systemd.services.nixlab-backup-cold = {
    description = "Sauvegarde cold Vaultwarden + push kDrive (quotidien)";
    path = [ pkgs.bash pkgs.nix pkgs.rclone pkgs.sqlite pkgs.incus pkgs.coreutils pkgs.findutils pkgs.gnutar pkgs.age pkgs.sops pkgs.jq ];
    serviceConfig = {
      Type = "oneshot";
      Environment = "HOME=/home/admin";
      TimeoutStartSec = "60min";
      ExecStart = [
        "/home/admin/nixlab/scripts/backup.sh"
        "/home/admin/nixlab/scripts/backup-push.sh kdrive"
      ];
    };
  };
  systemd.timers.nixlab-backup-cold = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:00:00";
      Persistent = true;
    };
  };

  system.stateVersion = "26.11";
}
