let
  constants = import ./constants.nix;
in
{
  description = "NixLab Lite";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    hardware = {
      url = "file://${constants.hardwareConfiguration}";
      flake = false;
    };
  };

  outputs = { nixpkgs, hardware, ... }: {
    nixosConfigurations.${constants.hostname} = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        ./addins/tailscale.nix
        ./addins/caddy.nix
        ./addins/vaultwarden.nix
        ./addins/qemu-guest.nix
        hardware
      ];
    };
  };
}
