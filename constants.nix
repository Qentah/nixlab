rec {
  hostname = "nixlab";
  hardwareConfiguration = "/etc/nixos/hardware-configuration.nix";

  repoDir = "/home/admin/nixlab";
  secretsDir = "${repoDir}/secrets";
  caddyEnvFile = "${secretsDir}/caddy.env";
  tailscaleAuthKeyFile = "${secretsDir}/tailscale.authkey";
}
