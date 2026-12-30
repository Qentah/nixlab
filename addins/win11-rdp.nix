{ config, lib, ... }:

let
  constants = import ../constants.nix;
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
}
