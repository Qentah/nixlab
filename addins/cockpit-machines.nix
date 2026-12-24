{ pkgs, ... }:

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
    openFirewall = false; # accès par tunnel SSH uniquement
    plugins = [ pkgs.cockpit-machines ];
  };

  # Fournit virt-install et virt-xml, appelés par le plugin Cockpit.
  environment.systemPackages = [ pkgs.virt-manager ];

  users.users.admin.extraGroups = [ "libvirtd" ];
}
