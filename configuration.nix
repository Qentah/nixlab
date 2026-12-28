{ config, pkgs, ... }:

let
  constants = import ./constants.nix;

  # SSH sur le LAN : le sous-réseau est celui attribué par DHCP sur
  # l'interface de la route par défaut (aucun CIDR codé en dur). Le script
  # insère une règle idempotente en tête de la chaîne nixos-fw.
  sshLanFirewallRule = pkgs.writeShellScript "ssh-lan-firewall-rule" ''
    set -euo pipefail
    ip=${pkgs.iproute2}/bin/ip
    awk=${pkgs.gawk}/bin/awk
    iptables=${pkgs.iptables}/bin/iptables
    iface="$("$ip" -4 route show default proto dhcp | "$awk" '{for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i + 1); exit }}')"
    [ -n "$iface" ] || exit 0
    cidr="$("$ip" -4 route show dev "$iface" proto dhcp scope link | "$awk" 'NR == 1 { print $1 }')"
    case "$cidr" in */*) ;; *) exit 0 ;; esac
    while "$iptables" -w 5 -C nixos-fw -p tcp --dport 22 -s "$cidr" -j nixos-fw-accept 2>/dev/null; do
      "$iptables" -w 5 -D nixos-fw -p tcp --dport 22 -s "$cidr" -j nixos-fw-accept
    done
    "$iptables" -w 5 -I nixos-fw 1 -p tcp --dport 22 -s "$cidr" -j nixos-fw-accept
  '';
in
{
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.systemd-boot.configurationLimit = 5;

  networking = {
    hostName = constants.hostname;
    useDHCP = true;
    firewall.enable = true;
  };

  time.timeZone = "Europe/Paris";
  i18n.defaultLocale = "fr_FR.UTF-8";

  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  # Un seul build à la fois et au plus 2 cœurs par build : évite les pics de RAM
  # quand Nix doit réellement compiler (les substituts restent utilisés d'abord).
  nix.settings.max-jobs = 1;
  nix.settings.cores = 2;

  # Garde-fou : le daemon (et donc tous les builds) ne peut plus affamer la VM.
  systemd.services.nix-daemon.serviceConfig = {
    MemoryAccounting = true;
    MemoryHigh = "3G";
    MemoryMax = "4G";
    MemorySwapMax = "4G";
    OOMPolicy = "continue";
  };

  # Après chaque bascule, ne garder que les 5 dernières générations et purger le store.
  systemd.services.nixlab-prune-generations = {
    description = "Purge des générations NixOS au-delà des cinq dernières";
    wantedBy = [ "multi-user.target" ];
    serviceConfig.Type = "oneshot";
    script = ''
      ${config.nix.package}/bin/nix-env --profile /nix/var/nix/profiles/system --delete-generations +5
      ${config.nix.package}/bin/nix-collect-garbage
    '';
  };

  systemd.paths.nixlab-prune-generations = {
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathChanged = "/run/current-system";
  };

  # 4 Gio de swap disque pour absorber les builds Nix lourds (OpenClaw).
  # Le service mkswap compare cette taille au fichier existant à chaque boot :
  # elle doit correspondre à /var/lib/swapfile (4096 Mio).
  swapDevices = [
    {
      device = "/var/lib/swapfile";
      size = 4 * 1024;
    }
  ];

  services.openssh = {
    enable = true;
    # Le port 22 n'est plus ouvert à tous : voir les règles firewall ci-dessous.
    openFirewall = false;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
      PermitEmptyPasswords = false;
      AllowUsers = [ "admin" ];
    };
  };

  # SSH limité à l'interface Tailscale et au LAN. Le sous-réseau LAN étant
  # attribué par DHCP, il est calculé dynamiquement (script ci-dessus) :
  # - au chargement du firewall (extraCommands, utile aussi au reload) ;
  # - au démarrage une fois le bail DHCP obtenu (service ci-dessous).
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ 22 ];
  networking.firewall.extraCommands = "${sshLanFirewallRule}";
  systemd.services.ssh-lan-firewall = {
    description = "Restreindre SSH au sous-réseau LAN attribué par DHCP";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" "firewall.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${sshLanFirewallRule}";
    };
  };

  programs.git.enable = true;

  users.users.admin = {
    isNormalUser = true;
    # Groupe users en lecture : openclaw peut lire le code de ~/nixlab (secrets/ reste 700).
    homeMode = "750";
    extraGroups = [ "wheel" ];
  };

  # Rebuild sans mot de passe : admin est déjà administrateur système.
  security.sudo.extraRules = [
    {
      users = [ "admin" ];
      commands = [
        {
          command = "/run/current-system/sw/bin/nixos-rebuild";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];

  system.stateVersion = "26.11";
}
