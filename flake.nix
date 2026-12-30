{
  description = "NixLab Lite";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    hardware = {
      url = "file:///etc/nixos/hardware-configuration.nix";
      flake = false;
    };
  };

  outputs =
    { nixpkgs, hardware, ... }:
    let
      constants = import ./constants.nix;
    in
    {
      nixosConfigurations.${constants.hostname} = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          ./configuration.nix
          ./addins/tailscale.nix
          ./addins/win11-rdp.nix
          ./addins/caddy.nix
          ./addins/vaultwarden.nix
          ./addins/restic.nix
          ./addins/notify.nix
          ./addins/qemu-guest.nix
          ./addins/cockpit-machines.nix
          ./addins/kdrive-sync.nix
          ./addins/openclaw.nix
          ./addins/vscode-tunnel.nix
          hardware.outPath
        ];
      };
    };
}
