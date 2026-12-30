{ config, lib, pkgs, ... }:

let
  constants = import ../constants.nix;

  # Réservation DHCP statique côté libvirt : l'IP de la VM Windows 11 devient
  # fixe, le forward RDP Tailscale (plus bas) reste donc valide.
  # Idempotent : `virsh net-update` échoue si l'entrée existe déjà, on lit donc
  # la config inactive avant d'agir.
  dhcpReservation = pkgs.writeShellScript "win11-dhcp-reservation" ''
    set -euo pipefail
    virsh="${lib.getExe' config.virtualisation.libvirtd.package "virsh"}"
    net=default
    mac="${constants.win11Mac}"

    if "$virsh" -c qemu:///system net-dumpxml "$net" --inactive 2>/dev/null \
      | grep -q "mac='$mac'"; then
      exit 0
    fi

    host="<host mac='$mac' name='${constants.win11VmName}' ip='${constants.win11RdpHost}'/>"
    if "$virsh" -c qemu:///system net-info "$net" 2>/dev/null | grep -q '^Active: *yes'; then
      "$virsh" -c qemu:///system net-update "$net" add-last ip-dhcp-host "$host" --config --live
    else
      "$virsh" -c qemu:///system net-update "$net" add-last ip-dhcp-host "$host" --config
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

  # Réservation DHCP de l'IP de la VM (référencée par win11RdpHost).
  systemd.services.win11-dhcp-reservation = {
    description = "Réserver l'IP ${constants.win11RdpHost} à la VM ${constants.win11VmName}";
    wantedBy = [ "multi-user.target" ];
    wants = [ "libvirtd.service" ];
    after = [ "libvirtd.service" ];
    unitConfig.OnFailure = [ "telegram-failure@win11-dhcp-reservation.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = dhcpReservation;
    };
  };
}
