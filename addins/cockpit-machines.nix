{ config, pkgs, lib, ... }:

let
  constants = import ../constants.nix;
in
{
  # Charge KVM au démarrage (VT-x doit être exposé par l'hébergeur).
  boot.kernelModules = [ "kvm-intel" ];

  virtualisation.libvirtd = {
    enable = true;
    dbus.enable = true; # requis par cockpit-machines
    qemu.swtpm.enable = true; # TPM 2.0 virtuel, requis par Windows 11
  };

  services.cockpit = {
    enable = true;
    openFirewall = false; # accès via Caddy ou tunnel SSH uniquement
    allowed-origins = [ "https://${constants.cockpitDomain}" ];
    plugins = [ pkgs.cockpit-machines ];
  };

  # Cockpit n'écoute que sur loopback (Caddy fait le reverse proxy).
  # Le "" vide les ListenStream= du paquet avant d'ajouter la nouvelle valeur.
  systemd.sockets.cockpit.listenStreams = lib.mkForce [
    ""
    "127.0.0.1:${toString config.services.cockpit.port}"
  ];

  # Cockpit n'est joignable que depuis le tailnet ; Caddy fournit le certificat.
  services.caddy.virtualHosts.${constants.cockpitDomain}.extraConfig = ''
    @notTailnet not remote_ip 100.64.0.0/10 fd7a:115c:a1e0::/48
    respond @notTailnet 403
    reverse_proxy https://127.0.0.1:${toString config.services.cockpit.port} {
      transport http {
        tls_insecure_skip_verify
      }
    }
  '';

  # virt-manager fournit virt-install/virt-xml au plugin Cockpit.
  # libvirt-dbus fournit sa règle Polkit, sinon Cockpit échoue sur
  # « no polkit agent available » pour org.libvirt.unix.manage.
  environment.systemPackages = [ pkgs.virt-manager pkgs.libvirt-dbus ];

  users.users.admin.extraGroups = [ "libvirtd" ];
}
