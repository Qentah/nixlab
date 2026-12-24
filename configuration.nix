{ ... }:

let
  constants = import ./constants.nix;
in
{
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  networking = {
    hostName = constants.hostname;
    useDHCP = true;
    firewall.enable = true;
  };

  time.timeZone = "Europe/Paris";
  i18n.defaultLocale = "fr_FR.UTF-8";

  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  # 8 Gio de swap disque pour absorber les builds Nix lourds (OpenClaw).
  swapDevices = [
    {
      device = "/var/lib/swapfile";
      size = 8 * 1024;
    }
  ];

  services.openssh = {
    enable = true;
    openFirewall = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
      PermitEmptyPasswords = false;
      AllowUsers = [ "admin" ];
    };
  };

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
