{
  description = "NixLab Lite";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    hardware = {
      url = "file:///etc/nixos/hardware-configuration.nix";
      flake = false;
    };
  };

  outputs = { nixpkgs, hardware, ... }: {
    nixosConfigurations.nixlab = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        ./addins/tailscale.nix
        ./addins/caddy.nix
        hardware
      ];
    };
  };
}
