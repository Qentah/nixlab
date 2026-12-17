# Configuration de l'hôte NixOS du lab « homelab-01 ».
# Déploiement : scripts/deploy.sh host (depuis /home/admin/nixlab sur l'hôte).
{ config, lib, pkgs, modulesPath, ... }:

let
  cfg = config.nixlab;
  baseDomain = cfg.baseDomain;
in
{
  imports = [
    /etc/nixos/hardware-configuration.nix
    ./networking.nix
    ./incus.nix
    ./backup.nix
  ];

  boot.loader.grub = {
    enable = true;
    device = "/dev/sda";
    useOSProber = true;
  };

  # Console série sur ttyS0 : messages de boot + démarrage automatique de
  # serial-getty@ttyS0 (sinon le service reste inactif au boot).
  boot.kernelParams = [ "console=ttyS0,115200" ];

  networking.hostName = "homelab-01";

  time.timeZone = "Europe/Paris";

  boot.supportedFilesystems = [ "btrfs" ];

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
    btrfs-progs
    git
    jq
  ];

  # Le pare-feu autorise SSH/HTTP/HTTPS et le port public Incus ; le bridge
  # Incus est déclaré de confiance pour que les conteneurs joignent l'hôte et Internet.
  # Le port UI Incus (nixlab.incusUiPort) n'est PLUS ouvert : l'UI/API Incus
  # n'écoute que sur le loopback (hosts/homelab-01/incus.nix) et est exposée
  # au LAN/Internet uniquement via Caddy (incus.<domaine>:<port public>).
  networking.nftables.enable = true;
  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ 22 80 cfg.vaultPublicPort cfg.incusPublicPort ];
    trustedInterfaces = [ cfg.network.bridge ];
    # Désactive le filtrage de chemin inverse strict pour permettre le trafic
    # provenant de sous-réseaux routés (ex. Tailscale subnet router) dont la
    # source (100.x.x.x) n'est pas directement joignable via ens18.
    checkReversePath = false;
  };

  # Caddy reverse proxy sur l'hôte : TLS public pour Vaultwarden et Incus,
  # certificat interne pour l'accès LAN par IP. Le port 80 redirige vers HTTPS.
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
    # sont servies via la CA interne (tls internal). Les blocs LAN sont liés
    # à l'adresse réservée par DHCP et transmise via NIXLAB_SSH_HOST.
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
      ${lib.optionalString (cfg.network.hostLanIp != "") ''
        http://${cfg.network.hostLanIp} {
          redir https://vault.${baseDomain}:${toString cfg.vaultPublicPort}{uri} permanent
        }
        ${cfg.network.hostLanIp}:${toString cfg.vaultPublicPort} {
          tls internal
          reverse_proxy ${cfg.network.vaultIp}:${toString cfg.vaultwardenPort}
        }
      ''}
      vault.${baseDomain}:${toString cfg.vaultPublicPort} {
        ${lib.optionalString (cfg.network.hostLanIp != "") "bind ${cfg.network.hostLanIp}"}
        tls {
          dns infomaniak {$INFOMANIAK_API_TOKEN}
        }
        reverse_proxy ${cfg.network.vaultIp}:${toString cfg.vaultwardenPort}
      }
      incus.${baseDomain}:${toString cfg.incusPublicPort} {
        # Incus écoute sur le loopback du même port ; la liaison à l'adresse
        # reçue par DHCP évite tout conflit entre Caddy et le démon.
        ${lib.optionalString (cfg.network.hostLanIp != "") "bind ${cfg.network.hostLanIp}"}
        tls {
          dns infomaniak {$INFOMANIAK_API_TOKEN}
        }
        reverse_proxy https://127.0.0.1:${toString cfg.incusUiPort} {
          transport http {
            tls_insecure_skip_verify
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

  # Agent invité QEMU : permet à Proxmox VE de communiquer avec la VM
  # (rapport d'IP, arrêt propre, etc.). Requis car l'hôte tourne dans une VM PVE.
  services.qemuGuest.enable = true;

  # Console série pour l'accès via Proxmox (ttyS0) ; désactive l'autologin
  # sur les getty pour éviter une session ouverte sans authentification.
  services.getty.autologinUser = null;
  systemd.services."serial-getty@ttyS0".enable = true;

  system.stateVersion = "26.11";
}
