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
    ./health.nix
    ./watchdog.nix
    ./events.nix
    ./notify.nix
    ./tailscale.nix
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
    # Il reste utile pour sudo et la console locale (Proxmox/ttyS0) ; SSH
    # n'accepte que les clés (voir services.openssh ci-dessous).
    # Pour une installation neuve, le définir ici avant le premier switch.
  };

  nix.settings = {
    experimental-features = [ "nix-command" "flakes" ];
  };

  # SSH : authentification par clé uniquement, restreinte à l'utilisateur
  # administrateur ; root et les mots de passe vides sont refusés. Les valeurs
  # sont en `lib.mkDefault` pour pouvoir rouvrir localement le mot de passe ou
  # root via une surcharge explicite (module non versionné) en cas de perte de
  # clé ; l'accès de secours reste la console Proxmox (ttyS0), qui utilise le
  # mot de passe défini sur l'hôte. Pour rouvrir root localement, surcharger
  # aussi `AllowUsers`. Aucun accès root SSH à l'hôte n'est utilisé : les
  # scripts se connectent en admin (puis sudo), y compris pour `nix copy` vers
  # les conteneurs ; l'administration des conteneurs passe par admin et
  # `incus exec`. `MaxAuthTries` reste au défaut :
  # les scripts `ssh -i` n'imposent pas `IdentitiesOnly=yes` et un agent SSH
  # chargé de plusieurs clés pourrait épuiser un quota trop bas avant la bonne.
  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = lib.mkDefault false;
      KbdInteractiveAuthentication = lib.mkDefault false;
      PermitRootLogin = lib.mkDefault "no";
      PermitEmptyPasswords = lib.mkDefault false;
      AllowUsers = lib.mkDefault [ cfg.adminUser ];
      LoginGraceTime = lib.mkDefault 30;
    };
  };

  environment.systemPackages = with pkgs; [
    btrfs-progs
    git
    jq
  ];

  # Le pare-feu autorise SSH/HTTP/HTTPS et le port public de l'UI Incus ; le
  # bridge Incus n'est PAS déclaré de confiance. Seuls les flux minimaux des
  # conteneurs vers l'hôte sont ouverts :
  # - DNS : le dnsmasq du bridge Incus écoute sur la passerelle
  #   (cfg.network.gateway) en TCP et UDP 53 ; c'est le résolveur distribué
  #   par le DHCP Incus et configuré explicitement dans vault-01 ;
  # - DHCP : requêtes des clients (dont l'image nixlab-base en DHCP) vers le
  #   serveur dnsmasq de l'hôte en UDP 67.
  # Le reste du trafic conteneurs → hôte est refusé. Le trafic conteneurs →
  # Internet reste assuré par le NAT Incus (`ipv4.nat=true`, table nftables
  # Incus) : le pare-feu NixOS ne filtre pas le forward par défaut
  # (`filterForward = false`). Hypothèse : bridge en IPv4 uniquement (preseed
  # incus.nix, aucun réglage IPv6) ; ICMP echo reste autorisé par `allowPing`
  # (défaut true) et ICMPv6 par le module nftables.
  # Pourquoi cfg.incusPublicPort (8443) reste ouvert : c'est le port d'écoute
  # de Caddy sur hostLanIp, nécessaire au contrôle `verify` et à l'accès
  # LAN/VPN. Le démon incusd, lui, n'écoute que sur le loopback
  # (hosts/homelab-01/incus.nix) : aucun accès direct n'existe. La restriction
  # d'accès (sources LAN/VPN uniquement, 403 sinon) est appliquée par Caddy
  # via un matcher `remote_ip` sur le site Incus — voir services.caddy.
  networking.nftables.enable = true;
  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ 22 80 cfg.vaultPublicPort cfg.incusPublicPort ];
    interfaces.${cfg.network.bridge} = {
      # DNS (dnsmasq Incus) + DHCP (client → serveur dnsmasq de l'hôte).
      allowedTCPPorts = [ 53 ];
      allowedUDPPorts = [ 53 67 ];
    };
    # Filtrage de chemin inverse strict (`true` équivaut à "strict" ; le défaut
    # de nixpkgs 26.11 est "loose"). Le client Tailscale optionnel est configuré
    # avec `useRoutingFeatures = "none"` (pas de subnet router ni d'exit node)
    # et ne doit pas faire passer ce réglage à "loose" ; ne le faire que si un
    # routage asymétrique est ajouté. Sinon les paquets dont la source n'est pas
    # joignable via l'interface d'entrée sont abandonnés en prerouting.
    checkReversePath = true;
  };

  # Caddy lit /var/lib/incus/server.crt au chargement de sa configuration
  # (tls_trust_pool) : attendre le service Incus au premier démarrage pour que
  # le certificat existe déjà.
  systemd.services.caddy.after = [ "incus.service" ];

  # Caddy reverse proxy sur l'hôte : TLS public pour Vaultwarden et Incus,
  # certificat interne pour l'accès LAN par IP. Le port 80 redirige vers HTTPS.
  services.caddy = {
    enable = true;
    # Utilisateur « caddy » dédié (défaut du module) : StateDirectory
    # /var/lib/caddy + ProtectHome gérés par systemd. En « root », le
    # $HOME du système est en lecture seule → Caddy échouait à écrire
    # certificats et locks (mkdir /root/.local: read-only file system).

    # Hôte headless : le magasin de confiance système est immuable sur NixOS
    # (généré au build/activation depuis security.pki.* ; /etc/ssl pointe vers
    # le store Nix, aucun magasin inscriptible) et la racine CA locale de Caddy
    # n'existe qu'au premier démarrage : impossible de l'inscrire dans
    # security.pki.*. On conserve donc skip_install_trust (sans lui, Caddy
    # échouait à installer sa racine CA locale à chaque démarrage :
    # « failed to install root certificate … tee: exit status 1 »).
    # La racine de la CA interne vit dans le stockage Caddy, sous
    # /var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt
    # (0600 caddy:caddy, répertoires 0700 ; à lire avec sudo). Elle ne sert
    # qu'au site IP en `tls internal` ; les sites publics vault./incus. ont
    # leur certificat ACME DNS-01 Infomaniak, indépendant de cette CA.
    # Distribution manuelle aux clients (ne jamais copier root.key) :
    #   sudo cat /var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt
    # puis importer le fichier dans le magasin de confiance du client. Si
    # /var/lib/caddy est effacé, Caddy régénère la CA : redistribuer root.crt.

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
        # UI/API d'administration Incus : accès limité aux plages privées
        # (RFC 1918, loopback et ULA via « private_ranges ») et au plan
        # d'adressage Tailscale 100.64.0.0/10, que « private_ranges » ne
        # couvre pas. `remote_ip` porte sur l'IP source réelle vue par Caddy
        # (pas d'en-tête X-Forwarded-For) : toute autre source reçoit un 403.
        # Le sous-réseau du bridge (cfg.network.subnet) appartient à RFC 1918,
        # donc à `private_ranges` : les ports 22/80/443/8443 restant joignables
        # depuis incusbr0, un conteneur (ex. vault-01, 10.20.10.20) pourrait
        # sinon atteindre l'UI Incus. On exclut donc explicitement le bridge
        # (@bridge → 403 AVANT @admin ; l'ordre des routes est validé par
        # `caddy adapt`). Le port 8443 reste ouvert dans le pare-feu hôte pour
        # Caddy ; c'est ici, et non en amont, que l'accès est restreint.
        @bridge remote_ip ${cfg.network.subnet}
        @admin remote_ip private_ranges 100.64.0.0/10
        handle @bridge {
          respond 403
        }
        handle @admin {
          reverse_proxy https://127.0.0.1:${toString cfg.incusUiPort} {
            transport http {
              # Vérifie le certificat TLS auto-signé d'Incus au lieu de
              # l'ignorer. Constaté sur l'hôte (incus-lts 7.0.2, Caddy
              # 2.11.9) : /var/lib/incus/server.crt est un certificat feuille
              # auto-signé (CA:FALSE, EKU serverAuth), 0644 root:root dans
              # /var/lib/incus (0711), lisible par l'utilisateur caddy ; ses
              # SAN sont les IP 127.0.0.1 et ::1 et le hostname au moment de
              # la génération (ici « nixos », et non « homelab-01 » : ne pas
              # mettre le hostname courant). On épingle donc le fichier et
              # on vérifie sur 127.0.0.1. Caddy lit ce fichier au chargement
              # de sa configuration : si Incus régénère server.crt
              # (suppression de /var/lib/incus ou bascule PKI/cluster),
              # recharger caddy (systemctl reload caddy) ; d'ici là le
              # backend échoue en 502 (fail-closed). Le fichier doit exister
              # au démarrage de Caddy (Incus l'écrit dès son premier start).
              tls_trust_pool file /var/lib/incus/server.crt
              tls_server_name 127.0.0.1
            }
          }
        }
        # Repli explicite : source hors LAN/VPN d'administration.
        handle {
          respond 403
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
