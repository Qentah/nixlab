{ config, lib, pkgs, ... }:

let
  constants = import ../constants.nix;

  # Réseau libvirt « default » en 192.168.100.0/24, avec l'IP de la VM Windows 11
  # réservée côté DHCP. Le réseau est redéfini (UUID et MAC du bridge conservés)
  # tandis que la réservation DHCP est déclarée dans le XML, de façon idempotente.
  # La VM cible du forward RDP reste joignable à une adresse fixe.
  win11Network = pkgs.writeShellScript "win11-network" ''
    set -euo pipefail
    virsh="${lib.getExe' config.virtualisation.libvirtd.package "virsh"}"
    net=default
    bridge=virbr0
    ip="${constants.win11Gateway}"
    netmask="255.255.255.0"
    rangeStart="${constants.win11DhcpRangeStart}"
    rangeEnd="${constants.win11DhcpRangeEnd}"
    mac="${constants.win11Mac}"
    vmName="${constants.win11VmName}"
    reservedIp="${constants.win11RdpHost}"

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
          <host mac='$mac' name='$vmName' ip='$reservedIp'/>
        </dhcp>
      </ip>
    </network>
    EOF
    }

    desired() {
      local cur="$1"
      grep -q "<bridge name='$bridge'" <<<"$cur" &&
      grep -q "<ip address='$ip' netmask='$netmask'>" <<<"$cur" &&
      grep -q "<range start='$rangeStart' end='$rangeEnd'/>" <<<"$cur" &&
      grep -q "<host mac='$mac' name='$vmName' ip='$reservedIp'/>" <<<"$cur"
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
  # Le module nixpkgs `services.tailscale.serve` ne gère que les Tailscale
  # Services (`svc:<nom>`), pas un forward TCP au niveau du nœud
  # (`tcp://<hostname>:3389` → `tcp://<vm>:3389`) : d'où ce service dédié.
  systemd.services.win11-rdp-serve = {
    description = "Forward RDP Tailscale vers la VM ${constants.win11VmName}";
    wantedBy = [ "multi-user.target" ];
    wants = [ "tailscaled.service" ];
    after = [
      "tailscaled.service"
      "tailscaled-autoconnect.service"
      "tailscaled-set.service"
    ];

    unitConfig.OnFailure = [ "telegram-failure@win11-rdp-serve.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      # Idempotent : écrase la config serve du nœud pour le port 3389.
      ExecStart = "${lib.getExe config.services.tailscale.package} serve --yes --bg --tcp 3389 tcp://${constants.win11RdpHost}:3389";
      # Pas de Restart= : systemd l'interdit pour Type=oneshot.
      # OnFailure= (ci-dessus) signale l'échec sur Telegram.
    };
  };

  # Réseau libvirt « default » en 192.168.100.0/24 et réservation DHCP de la VM.
  systemd.services.win11-network = {
    description = "Réseau libvirt default (192.168.100.0/24) + réservation IP ${constants.win11RdpHost}";
    wantedBy = [ "multi-user.target" ];
    wants = [ "libvirtd.service" ];
    after = [ "libvirtd.service" ];
    unitConfig.OnFailure = [ "telegram-failure@win11-network.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = win11Network;
    };
  };
}
