{ config, pkgs, lib, ... }:

let
  constants = import ../constants.nix;

  # Réseau libvirt « default » du lab : sous-réseau, gateway et plage DHCP
  # définis dans constants.nix (cockpitNetwork*). Idempotent : le réseau n'est
  # redéfini que si sa configuration diverge (UUID et MAC du bridge conservés).
  cockpitNetwork = pkgs.writeShellScript "cockpit-network" ''
    set -euo pipefail
    virsh="${lib.getExe' config.virtualisation.libvirtd.package "virsh"}"
    net=default
    bridge=virbr0
    ip="${constants.cockpitNetworkGateway}"
    netmask="255.255.255.0"
    rangeStart="${constants.cockpitNetworkDhcpRangeStart}"
    rangeEnd="${constants.cockpitNetworkDhcpRangeEnd}"

    xml() {
      local uuidBlock="$1" macBlock="$2"
      cat <<EOF
    <network>
      <name>$net</name>
    $uuidBlock
      <forward mode='nat'/>
      <bridge name='$bridge' stp='on' delay='0'/>
    $macBlock
      <ip address='$ip' netmask='$netmask'>
        <dhcp>
          <range start='$rangeStart' end='$rangeEnd'/>
        </dhcp>
      </ip>
    </network>
    EOF
    }

    desired() {
      local cur="$1"
      grep -q "<bridge name='$bridge'" <<<"$cur" &&
      grep -q "<ip address='$ip' netmask='$netmask'>" <<<"$cur" &&
      grep -q "<range start='$rangeStart' end='$rangeEnd'/>" <<<"$cur"
    }

    if "$virsh" -c qemu:///system net-info "$net" >/dev/null 2>&1; then
      cur="$("$virsh" -c qemu:///system net-dumpxml "$net" --inactive)"
      if desired "$cur"; then
        exit 0
      fi
      uuid="$("$virsh" -c qemu:///system net-uuid "$net")"
      macAddr="$(grep -o "mac address='[^']*'" <<<"$cur" | head -1 | sed "s/.*='\(.*\)'/\1/")"
      uuidBlock="  <uuid>$uuid</uuid>"
      macBlock=""
      [ -n "$macAddr" ] && macBlock="  <mac address='$macAddr'/>"
      tmp="$(mktemp)"
      xml "$uuidBlock" "$macBlock" > "$tmp"
      "$virsh" -c qemu:///system net-define "$tmp" >/dev/null
      rm -f "$tmp"
      if "$virsh" -c qemu:///system net-info "$net" | grep -q '^Active: *yes'; then
        "$virsh" -c qemu:///system net-destroy "$net"
        "$virsh" -c qemu:///system net-start "$net"
      fi
    else
      tmp="$(mktemp)"
      xml "" "" > "$tmp"
      "$virsh" -c qemu:///system net-define "$tmp" >/dev/null
      rm -f "$tmp"
      "$virsh" -c qemu:///system net-autostart "$net" >/dev/null
      "$virsh" -c qemu:///system net-start "$net"
    fi
  '';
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

  # Réseau libvirt « default » (192.168.100.0/24) : bridge, gateway et plage
  # DHCP. Les réservations par VM sont gérées par les addins consommateurs
  # (ex. win11-rdp.nix).
  systemd.services.cockpit-network = {
    description = "Réseau libvirt default (${constants.cockpitNetworkGateway}/24)";
    wantedBy = [ "multi-user.target" ];
    wants = [ "libvirtd.service" ];
    after = [ "libvirtd.service" ];
    unitConfig.OnFailure = [ "telegram-failure@cockpit-network.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = cockpitNetwork;
    };
  };
}
