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

  # virt-manager fournit virt-install/virt-xml au plugin Cockpit.
  # libvirt-dbus fournit sa règle Polkit, sinon Cockpit échoue sur
  # « no polkit agent available » pour org.libvirt.unix.manage.
  environment.systemPackages = [ pkgs.virt-manager pkgs.libvirt-dbus ];

  users.users.admin.extraGroups = [ "libvirtd" ];
}
